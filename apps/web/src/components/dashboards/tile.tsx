// One dashboard tile (02 §10.9 "Tiles and views"): a saved insight drawn at the tile's size under the dashboard's
// variables, one number of it (stat, with the previous period's delta and a sparkline for trends), an SQL view tile
// (until transforms run: its untransformed table), markdown text, or an action button that runs a script's job. Each tile loads, fails and retries on its own
// (DESIGN.md "States": per-widget errors), and its menu opens, refreshes, resizes, moves and removes it.

import { Link, useNavigate, useRouterState } from "@tanstack/react-router";
import {
  ArrowLeft,
  ArrowRight,
  ChartColumn,
  MessageSquarePlus,
  Pencil,
  RefreshCw,
  Scaling,
  SquareArrowOutUpRight,
  Trash2,
} from "lucide-react";
import { type CSSProperties, type ReactNode, useEffect, useMemo, useRef, useState } from "react";
import { spendColumns } from "@/components/ad-spend/spend-insight-editor";
import { AnnotationScope, useAnnotationsHere } from "@/components/annotations/context";
import { BarList } from "@/components/charts/bar-list";
import { DataTable } from "@/components/charts/chart-frame";
import { toColumns } from "@/components/charts/data";
import { fmtNumber, fmtRatio } from "@/components/charts/format";
import { TimeSeries, type TimeSeriesMode } from "@/components/charts/time-series";
import { ActionTileBody } from "@/components/dashboards/action-tile";
import { ExternalTileBody } from "@/components/dashboards/external-tile";
import { isObsTile, ObsTileBody } from "@/components/dashboards/obs-tile";
import { UnsupportedTileBody } from "@/components/dashboards/unsupported-tile";
import { useMedia, WidgetBody } from "@/components/dashboards/widgets";
import { type ExportActions, exportSubmenu, useExport } from "@/components/exports/export-menu";
import { isRange, type Range } from "@/components/filter-bar";
import { useMarkdown } from "@/components/git/highlight";
import { EntityIcon } from "@/components/icons/entity-icon";
import { KindLabel } from "@/components/insights/kinds";
import { ResultView, type Viz } from "@/components/insights/result-view";
import { isShareViz, ShareChart, ShareTable } from "@/components/insights/share-viz";
import { formatKpi, KpiCard } from "@/components/kpi";
import { Panel } from "@/components/page";
import { SqlChart } from "@/components/sql/sql-chart";
import { ChartSkeleton, EmptyState, QueryError } from "@/components/states";
import {
  type ActionList,
  ActionMenu,
  actionGroups,
  CardActions,
  ContextMenu,
  type MenuAction,
} from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { TIMED_INSIGHTS } from "@/lib/annotations";
import { useOpQuery } from "@/lib/api";
import {
  type DashboardVariables,
  fillTitle,
  SIZES,
  type Size,
  sizeOf,
  type Tile,
  withVariables,
} from "@/lib/dashboards";
import { type ExportTarget, withoutEnv } from "@/lib/exports";
import { type MessageKey, t } from "@/lib/i18n";
import { hourCycle, summaryText, viewerLocale, viewerZone } from "@/lib/insights/time-heatmap";
import type {
  FunnelResult,
  InsightQuery,
  InsightResult,
  SavedInsight,
  TrendsResult,
} from "@/lib/insights/types";
import { insightQueryKey, useInsightQuery } from "@/lib/insights/use-insight-query";
import {
  cellText,
  defaultViz,
  isNumericType,
  type SqlResult,
  type Viz as SqlViz,
  vizReady,
} from "@/lib/sql";
import { cn } from "@/lib/utils";

/** Grid row height and gap in px (the grid's `auto-rows` and `gap` match). */
export const ROW_PX = 104;
export const GAP_PX = 16;
export const HEADER_PX = 44;
export const tilePx = (h: number) => h * ROW_PX + (h - 1) * GAP_PX;

export interface TileContext {
  envId: string;
  timeZone: string;
  range: Range;
  variables: DashboardVariables;
  /** `insights.run` variables of SQL tiles (bounds fixed at the last refresh) */
  sqlVariables: Record<string, unknown>;
  /** bumps on "Refresh all" */
  refresh: number;
  /** the dashboard whose action tiles run (none on a view: its actions do not run) */
  dashboardId?: string;
  /** the environment asks for confirmations: action tiles ask before running unless set otherwise */
  confirmActions?: boolean;
  /** jobs:write: action tiles may run */
  canRunActions?: boolean;
}

export interface TileActions {
  canWrite: boolean;
  first: boolean;
  last: boolean;
  onResize: (size: Size) => void;
  onMove: (by: -1 | 1) => void;
  onRemove: () => void;
  onEditText: () => void;
  /** edits an action tile's job, button and form */
  onEditAction?: () => void;
  /** edits an external tile's connector query */
  onEditExternal?: () => void;
  /** edits a trace, log, metric or web vitals tile, or the query of an unsupported one */
  onEditObs?: () => void;
  /** edits a SQL insight tile's chart */
  onEditChart?: () => void;
}

/** A tile's grid placement: below `lg` tiles stack (stats and KPIs two by two) at their content's height; from `lg`
 * they take their grid size. */
export function tileSpan(tile: Tile) {
  return {
    className: cn(
      tile.type === "stat" || tile.widget === "kpi" ? "col-span-6" : "col-span-12",
      "lg:[grid-column:span_var(--w)/span_var(--w)] lg:[grid-row:span_var(--h)/span_var(--h)]",
    ),
    style: { "--w": tile.w, "--h": tile.h } as CSSProperties,
  };
}

/** A text tile that is one heading, one row high (a Grafana row): it is drawn on the page, over its tiles. */
const isHeading = (tile: Tile) =>
  tile.type === "text" &&
  !tile.title &&
  tile.h === 1 &&
  /^#{1,6} .*$/.test(tile.text?.trim() ?? "");

/** The dashboard context with a tile's `lock` (15 §5.1) applied: its own range and interval. */
export function lockedCtx(tile: Tile, ctx: TileContext): TileContext {
  const range = tile.lock?.range;
  const interval = tile.lock?.interval;
  if (!range && !interval) return ctx;
  // shortcut: a locked range does not reach a SQL tile's {date_from}/{date_to}; recompute sqlVariables when one asks
  return {
    ...ctx,
    ...(range && isRange(range) ? { range } : {}),
    ...(interval ? { variables: { ...ctx.variables, interval } } : {}),
  };
}

export function DashboardTile({
  tile,
  insight: saved,
  insightsLoading,
  href,
  ctx: dashCtx,
  actions,
  fill,
}: {
  tile: Tile;
  insight: SavedInsight | undefined;
  insightsLoading: boolean;
  /** the insight's page (builder or SQL editor) */
  href?: string;
  ctx: TileContext;
  actions: TileActions;
  /** fills a grid cell its parent places (the view editor) instead of placing itself */
  fill?: boolean;
}) {
  const [refreshing, setRefreshing] = useState(0);
  const [asTable, setAsTable] = useState(false);
  const lg = useMedia("(min-width: 1024px)");
  const ctx = lockedCtx(tile, dashCtx);
  // a query tile draws its inline AST as an unsaved insight
  const insight =
    tile.type === "query" && tile.query
      ? ({
          id: tile.id,
          name: tile.title || t("views.query_tile"),
          query: tile.query,
          updated_at: JSON.stringify(tile.query),
        } as SavedInsight)
      : saved;
  const external = tile.type === "external";
  const obs = isObsTile(tile);
  const title =
    (tile.title && fillTitle(tile.title, ctx.variables.params)) ||
    insight?.name ||
    (external ? String(tile.config?.connector ?? "") : "") ||
    (obs ? t(`obs_tile.kind_${tile.type}` as MessageKey) : "") ||
    (tile.type === "text" ? "" : t("dash.tile_missing_title"));
  const placed = tileSpan(tile);
  const span = fill ? "h-full" : placed.className;
  const style = fill ? undefined : placed.style;
  const bodyPx = tilePx(tile.h) - HEADER_PX - GAP_PX;
  // a widget's own refresh only where its menu exists anyway (the Overview's widgets stay menu-free)
  const onRefresh =
    tile.type === "text" ||
    tile.type === "action" ||
    tile.type === "unsupported" ||
    (tile.type === "widget" && !actions.canWrite)
      ? undefined
      : () => setRefreshing((n) => n + 1);
  const exp = useExport(
    insight &&
      tile.type !== "text" &&
      tile.type !== "action" &&
      tile.type !== "widget" &&
      insight.query.kind !== "otel_metric" &&
      insight.query.kind !== "ad_spend"
      ? tileExport(tile, insight, ctx, title)
      : null,
  );
  const annotations = useAnnotationsHere();
  // a chart over time: what annotations mark
  const timed =
    tile.type !== "stat" &&
    (insight ? TIMED_INSIGHTS.includes(insight.query.kind) : obs || external);
  const list = tileActions(tile, {
    onAnnotate: timed && annotations?.canWrite ? () => annotations.write() : undefined,
    href: insight && tile.type !== "query" ? href : undefined,
    actions,
    onRefresh,
    asTable:
      external ||
      (obs &&
        tile.type !== "trace_list" &&
        tile.type !== "log_stream" &&
        tile.type !== "web_vitals") ||
      (insight && (tile.type === "insight" || tile.type === "query"))
        ? asTable
        : undefined,
    onAsTable: setAsTable,
    exp,
  });
  const menu = (
    <>
      <ActionMenu
        actions={list}
        size="icon-sm"
        label={t("dash.tile_actions", { name: tile.title || t("dash.tile") })}
      />
      {exp.dialog}
    </>
  );
  const tick = ctx.refresh + refreshing;

  if (tile.type === "widget")
    return (
      <ContextMenu
        actions={list}
        className={cn("relative min-w-0", span)}
        style={style}
        data-tile={tile.id}
      >
        <CardActions.Provider value={list}>
          <WidgetBody
            tile={tile}
            range={ctx.range}
            height={lg ? tilePx(tile.h) : undefined}
            menu={actionGroups(list).length > 0 ? menu : null}
            refresh={ctx.refresh + refreshing}
          />
        </CardActions.Provider>
      </ContextMenu>
    );

  const body = (() => {
    if (tile.type === "text") return <Markdown text={tile.text ?? ""} />;
    if (tile.type === "action")
      return (
        <ActionTileBody
          tile={tile}
          dashboardId={ctx.dashboardId ?? ""}
          envId={ctx.envId}
          confirmByDefault={!!ctx.confirmActions}
          canRun={!!ctx.canRunActions && !!ctx.dashboardId}
        />
      );
    if (external)
      return (
        <ExternalTileBody tile={tile} ctx={ctx} tick={tick} height={bodyPx} asTable={asTable} />
      );
    if (obs)
      return <ObsTileBody tile={tile} ctx={ctx} tick={tick} height={bodyPx} asTable={asTable} />;
    if (tile.type === "unsupported")
      return (
        <UnsupportedTileBody
          config={tile.config}
          onEdit={actions.canWrite ? actions.onEditObs : undefined}
        />
      );
    if (!insight)
      return insightsLoading ? (
        // stacked on a phone a tile is as tall as its content, at least a stat
        <div className="max-lg:min-h-38">
          <ChartSkeleton height={Math.max(bodyPx - 8, 40)} />
        </div>
      ) : (
        <EmptyState
          variant="error"
          title={t("dash.tile_missing")}
          description={t("dash.tile_missing_body")}
          action={
            actions.canWrite && (
              <Button size="sm" variant="outline" onClick={actions.onRemove}>
                {t("dash.remove_tile")}
              </Button>
            )
          }
        />
      );
    if (insight.query.kind === "ad_spend")
      return <SpendTileBody insight={insight} ctx={ctx} tick={tick} height={bodyPx} />;
    if (insight.query.kind === "otel_metric")
      return (
        <MetricTileBody
          tile={tile}
          insight={insight}
          ctx={ctx}
          tick={tick}
          height={bodyPx}
          asTable={asTable}
        />
      );
    return insight.query.kind === "sql" ? (
      <SqlTileBody
        tile={tile}
        insight={insight}
        ctx={ctx}
        tick={tick}
        height={bodyPx}
        asTable={asTable}
      />
    ) : (
      <AstTileBody
        tile={tile}
        insight={insight}
        ctx={ctx}
        tick={tick}
        height={bodyPx}
        asTable={asTable}
      />
    );
  })();

  if (isHeading(tile))
    return (
      <ContextMenu
        actions={list}
        className={cn("flex min-w-0 items-end gap-2 lg:self-end", span)}
        style={style}
        data-tile={tile.id}
        data-heading
      >
        <div className="min-w-0 flex-1 overflow-hidden">{body}</div>
        <div className="shrink-0" data-export-skip>
          {menu}
        </div>
      </ContextMenu>
    );

  // a stat, and a text or action tile without a title, have no header: the menu floats top right
  if (tile.type === "stat" || ((tile.type === "text" || tile.type === "action") && !tile.title))
    return (
      <ContextMenu
        actions={list}
        className={cn("relative flex flex-col overflow-hidden", span)}
        data-stat
        style={style}
        data-tile={tile.id}
        render={<Panel />}
      >
        <div className="absolute end-2 top-2 z-10" data-export-skip>
          {menu}
        </div>
        {tile.type === "text" || tile.type === "action" ? (
          <div className="min-h-0 flex-1 overflow-auto p-4 pe-12">{body}</div>
        ) : (
          <CardActions.Provider value={list}>{body}</CardActions.Provider>
        )}
      </ContextMenu>
    );

  return (
    <ContextMenu
      actions={list}
      className={cn("flex min-w-0 flex-col overflow-hidden", span)}
      style={style}
      data-tile={tile.id}
      render={<Panel />}
    >
      <header className="flex h-11 shrink-0 items-center gap-2 ps-4 pe-2">
        {title && insight?.icon && <EntityIcon icon={insight.icon} size={16} />}
        {title && (
          <h2 className="min-w-0 truncate text-section" title={title}>
            {href && insight ? (
              <Link
                to={href as "/"}
                className="rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
              >
                {title}
              </Link>
            ) : (
              title
            )}
          </h2>
        )}
        {insight && tile.w >= 4 && (
          <KindLabel kind={insight.query.kind} className="shrink-0 text-meta" />
        )}
        <div className="ms-auto shrink-0" data-export-skip>
          {menu}
        </div>
      </header>
      <CardActions.Provider value={list}>
        <div className="min-h-0 flex-1 overflow-auto px-4 pb-4">
          <AnnotationScope insightId={tile.insight_id ?? undefined}>{body}</AnnotationScope>
        </div>
      </CardActions.Provider>
    </ContextMenu>
  );
}

/** What a tile's Export exports: its insight under the dashboard's range, interval and filters, as drawn. */
function tileExport(
  tile: Tile,
  insight: SavedInsight,
  ctx: TileContext,
  title: string,
): ExportTarget {
  const chart = () => document.querySelector<HTMLElement>(`[data-tile=${JSON.stringify(tile.id)}]`);
  if (insight.query.kind === "sql")
    return {
      envId: ctx.envId,
      source: { insight_id: insight.id },
      title,
      variables: ctx.sqlVariables,
      ...(ctx.variables.params ? { params: ctx.variables.params } : {}),
      viz: { ...(insight.query as { viz?: SqlViz }).viz, ...(tile.viz as SqlViz | undefined) },
      chart,
    };
  const { viz, ...ast } = insight.query as InsightQuery & { viz?: Viz };
  const q = withVariables(
    ast as InsightQuery,
    ctx.range,
    ctx.variables.interval,
    ctx.variables.filters,
  );
  return {
    envId: ctx.envId,
    source: { ast: withoutEnv(insightQueryKey(ctx.envId, q)[1]) },
    title,
    viz: { ...viz, ...(tile.viz as Viz | undefined) },
    chart,
  };
}

/** "Size" with the sizes as a submenu, the tile's own one checked. */
export const sizeAction = (tile: Tile, onSize: (s: Size) => void): MenuAction => ({
  id: "size",
  label: t("dash.size"),
  icon: <Scaling aria-hidden />,
  items: (Object.keys(SIZES) as Size[]).map((s) => ({
    id: s,
    label: t(`dash.size_${s}` as MessageKey),
    checked: sizeOf(tile) === s,
    onSelect: () => onSize(s),
  })),
});

export const moveActions = (
  first: boolean,
  last: boolean,
  onMove: (by: -1 | 1) => void,
): MenuAction[] => [
  {
    id: "earlier",
    label: t("dash.move_earlier"),
    icon: <ArrowLeft aria-hidden />,
    disabled: first,
    onSelect: () => onMove(-1),
  },
  {
    id: "later",
    label: t("dash.move_later"),
    icon: <ArrowRight aria-hidden />,
    disabled: last,
    onSelect: () => onMove(1),
  },
];

/** A tile's actions, of its "…" and its context menu. */
function tileActions(
  tile: Tile,
  {
    href,
    actions,
    onRefresh,
    asTable,
    onAsTable,
    onAnnotate,
    exp,
  }: {
    href?: string;
    actions: TileActions;
    onRefresh?: () => void;
    /** the "View as table" state of a chart tile; undefined hides the item */
    asTable?: boolean;
    onAsTable: (on: boolean) => void;
    onAnnotate?: () => void;
    exp: ExportActions;
  },
): ActionList {
  const edit = (id: string, label: string, onSelect: (() => void) | undefined | false) =>
    !!onSelect && { id, label, icon: <Pencil aria-hidden />, onSelect };
  const write: ActionList = actions.canWrite
    ? [
        "separator",
        edit("edit", t("dash.edit_text"), tile.type === "text" && actions.onEditText),
        edit("edit", t("ext.edit"), tile.type === "external" && actions.onEditExternal),
        edit("edit", t("obs_tile.edit_ellipsis"), isObsTile(tile) && actions.onEditObs),
        edit(
          "edit",
          t("gjson.edit_query"),
          tile.type === "unsupported" && !!tile.config?.query && actions.onEditObs,
        ),
        edit("edit", t("dash.edit_action"), tile.type === "action" && actions.onEditAction),
        !!actions.onEditChart && {
          id: "chart",
          label: t("dash.edit_chart_ellipsis"),
          icon: <ChartColumn aria-hidden />,
          onSelect: actions.onEditChart,
        },
        sizeAction(tile, actions.onResize),
        ...moveActions(actions.first, actions.last, actions.onMove),
        {
          id: "remove",
          label: t("dash.remove_tile"),
          icon: <Trash2 aria-hidden />,
          destructive: true,
          confirm: "undo",
          onSelect: actions.onRemove,
        },
      ]
    : [];
  return [
    !!href && {
      id: "open",
      label: t("dash.open_insight"),
      icon: <SquareArrowOutUpRight aria-hidden />,
      href,
    },
    !!onRefresh && {
      id: "refresh",
      label: t("dash.refresh_tile"),
      icon: <RefreshCw aria-hidden />,
      onSelect: onRefresh,
    },
    asTable !== undefined && {
      id: "table",
      label: t("chart.view_table"),
      checked: asTable,
      onSelect: () => onAsTable(!asTable),
    },
    // a right click on the chart offers it at that time instead
    !!onAnnotate && {
      id: "annotate",
      label: t("ann.add_ellipsis"),
      icon: <MessageSquarePlus aria-hidden />,
      onSelect: onAnnotate,
    },
    exp.ready && exportSubmenu(exp),
    ...write,
  ];
}

/** Re-runs `refresh` when `tick` changes after the first render (a tile's or the dashboard's Refresh). */
function useTick(tick: number, refresh: () => void) {
  const seen = useRef(tick);
  useEffect(() => {
    if (seen.current === tick) return;
    seen.current = tick;
    refresh();
  }, [tick, refresh]);
}

const seriesName = (s: { label: string; breakdown: string | null }) =>
  s.breakdown == null ? s.label : `${s.label} · ${s.breakdown || t("insights.none_value")}`;
const sum = (data: { value: number | null }[]) => data.reduce((a, p) => a + (p.value ?? 0), 0);

function AstTileBody({
  tile,
  insight,
  ctx,
  tick,
  height,
  asTable,
}: {
  tile: Tile;
  insight: SavedInsight;
  ctx: TileContext;
  tick: number;
  height: number;
  asTable?: boolean;
}) {
  const { viz: saved, ...ast } = insight.query as InsightQuery & { viz?: Viz };
  const viz = { ...saved, ...(tile.viz as Viz | undefined) };
  const stat = tile.type === "stat";
  const filtersKey = JSON.stringify(ctx.variables.filters ?? []);
  // the saved query is identified by the insight's version, the dashboard filters by their JSON
  // biome-ignore lint/correctness/useExhaustiveDependencies: see above
  const sent = useMemo(() => {
    const q = withVariables(
      ast as InsightQuery,
      ctx.range,
      ctx.variables.interval,
      ctx.variables.filters,
    );
    return stat && q.kind === "trends" ? { ...q, compare: "previous_period" as const } : q;
  }, [insight.id, insight.updated_at, ctx.range, ctx.variables.interval, filtersKey, stat]);
  const result = useInsightQuery(ctx.envId, sent);
  useTick(tick, result.refresh);
  const [segment, setSegment] = useTileSegment(tile.id);

  if (result.isError)
    return <QueryError error={result.error} retry={() => void result.refetch()} className="m-4" />;
  if (!result.data)
    return stat ? (
      <StatValue label={tileLabel(tile, insight)} loading />
    ) : (
      <ChartSkeleton height={Math.max(height - 8, 40)} />
    );
  return (
    <AstResult
      result={result.data}
      viz={viz}
      stat={stat}
      label={tileLabel(tile, insight)}
      height={height}
      timeZone={ctx.timeZone}
      fetching={result.isFetching}
      asTable={asTable}
      math={(ast as InsightQuery).series?.[0]?.math}
      segment={segment}
      onSegment={setSegment}
    />
  );
}

/** An OpenTelemetry metric insight's tile (#237): insights.run under the dashboard's range, drawn like a trend. */
function MetricTileBody({
  tile,
  insight,
  ctx,
  tick,
  height,
  asTable,
}: {
  tile: Tile;
  insight: SavedInsight;
  ctx: TileContext;
  tick: number;
  height: number;
  asTable?: boolean;
}) {
  const run = useOpQuery<InsightResult>(
    "insights.run",
    { env_id: ctx.envId, id: insight.id, variables: ctx.sqlVariables },
    { staleTime: 0, refetchOnWindowFocus: false },
  );
  useTick(tick, run.refetch);
  const stat = tile.type === "stat";
  if (run.isError)
    return <QueryError error={run.error} retry={() => void run.refetch()} className="m-4" />;
  if (!run.data)
    return stat ? (
      <StatValue label={tileLabel(tile, insight)} loading />
    ) : (
      <ChartSkeleton height={Math.max(height - 8, 40)} />
    );
  const saved = (insight.query as { viz?: Viz }).viz;
  return (
    <AstResult
      result={run.data}
      viz={{ ...saved, ...(tile.viz as Viz | undefined) }}
      stat={stat}
      label={tileLabel(tile, insight)}
      height={height}
      timeZone="UTC"
      fetching={run.isFetching}
      asTable={asTable}
    />
  );
}

/** An `ad_spend` insight (22 §10.3): raw spend rows by its dimensions, as a table. */
function SpendTileBody({
  insight,
  ctx,
  tick,
  height,
}: {
  insight: SavedInsight;
  ctx: TileContext;
  tick: number;
  height: number;
}) {
  const run = useOpQuery<{ rows: Record<string, string | number | null>[] }>(
    "insights.run",
    { env_id: ctx.envId, id: insight.id, variables: ctx.sqlVariables },
    { staleTime: 0, refetchOnWindowFocus: false },
  );
  useTick(tick, run.refetch);
  if (run.isError)
    return <QueryError error={run.error} retry={() => void run.refetch()} className="m-4" />;
  if (!run.data) return <ChartSkeleton height={Math.max(height - 8, 40)} />;
  const { dims, columns } = spendColumns(run.data.rows);
  return (
    <div className="min-h-0 flex-1 overflow-auto p-3">
      <DataTable
        caption={insight.name}
        columns={columns}
        rows={run.data.rows.map((r) => columns.map((c) => r[c] ?? null))}
        numeric={(i) => i >= dims.length}
      />
    </div>
  );
}

/** A time heatmap tile's segment, kept in `?seg.<tileId>=` (15 §3.9) where the page keeps it. */
function useTileSegment(id: string) {
  const navigate = useNavigate();
  const key = `seg.${id}`;
  const value = useRouterState({
    select: (s) => (s.location.search as Record<string, unknown>)[key],
  });
  const set = (seg: string) =>
    void navigate({
      to: ".",
      search: (prev: Record<string, unknown>) => ({ ...prev, [key]: seg }),
      replace: true,
    } as never);
  return [typeof value === "string" ? value : undefined, set] as const;
}

/** An AST insight's result drawn in a tile (also the shared view's tiles, `/s/$token`). */
export function AstResult({
  result: r,
  viz,
  stat,
  label,
  height,
  timeZone,
  fetching,
  asTable,
  math,
  segment,
  onSegment,
}: {
  result: InsightResult;
  viz: Viz;
  stat: boolean;
  label: string;
  height: number;
  timeZone: string;
  fetching?: boolean;
  /** "View as table" from the tile menu */
  asTable?: boolean;
  /** time heatmaps: the series math, and the segment shown (`?seg.<tileId>=` on dashboards) */
  math?: string | null;
  segment?: string;
  onSegment?: (key: string) => void;
}) {
  if (stat) return <AstStat label={label} result={r} segment={segment} />;
  const share = r.kind === "trends" && isShareViz(viz.type);
  return (
    <div className={cn(fetching && "opacity-60")}>
      {r.kind === "trends" && share && asTable ? (
        <ShareTable result={r} caption={label} />
      ) : r.kind === "trends" && share ? (
        <ShareChart result={r} viz={viz} label={label} height={height - 36} />
      ) : r.kind === "trends" && asTable ? (
        <ResultView result={r} viz={{ type: "table" }} timeZone={r.timezone ?? timeZone} />
      ) : r.kind === "trends" && viz.type !== "number" && viz.type !== "table" ? (
        <TrendsChart
          result={r}
          mode={(viz.type ?? "line") as TimeSeriesMode}
          height={height - 36}
        />
      ) : r.kind === "funnel" && r.results?.length ? (
        <FunnelSteps result={r} />
      ) : (
        <ResultView
          result={r}
          viz={viz}
          timeZone={(r as { timezone?: string }).timezone ?? timeZone}
          math={math}
          segment={segment}
          onSegment={onSegment}
          height={height}
        />
      )}
    </div>
  );
}

const tileLabel = (tile: Tile, insight: SavedInsight) => tile.title || insight.name;

/** A funnel in a tile: one bar per step (users), its conversion from the first step beside it. */
export function FunnelSteps({ result: r }: { result: FunnelResult }) {
  const steps = r.results?.[0]?.steps ?? [];
  const last = steps.at(-1);
  return (
    <div className="flex flex-col gap-3">
      {last && (
        <p className="text-meta text-muted-foreground tabular-nums">
          {t("dash.funnel_summary", {
            rate: fmtRatio(last.conversion_rate),
            users: fmtNumber(last.count),
          })}
        </p>
      )}
      <BarList
        label={t("insights.chart", { kind: t("kind.funnel") })}
        format={fmtNumber}
        rows={steps.map((s) => ({
          label: `${s.step + 1}. ${s.label}`,
          value: s.count,
          note: fmtRatio(s.conversion_rate),
        }))}
      />
    </div>
  );
}

export function TrendsChart({
  result: r,
  mode,
  height,
}: {
  result: TrendsResult;
  mode: TimeSeriesMode;
  height: number;
}) {
  const shown = r.formula?.length ? r.formula : r.series;
  const cols = useMemo(
    () => toColumns(shown.map((s) => ({ label: seriesName(s), data: s.data }))),
    [shown],
  );
  if (!cols.xs.length)
    return (
      <p className="py-8 text-center text-muted-foreground text-sm">{t("insights.no_data")}</p>
    );
  return (
    <TimeSeries
      cols={cols}
      mode={mode}
      height={Math.max(height, 80)}
      label={t("insights.chart", { kind: t("kind.trends") })}
      interval={r.interval}
      timeZone={r.timezone}
    />
  );
}

export function AstStat({
  label,
  result: r,
  segment,
}: {
  label: string;
  result: InsightResult;
  /** time heatmaps: the tile's chosen segment (`?seg.<tileId>=`), else the first */
  segment?: string;
}) {
  if (r.kind === "trends") {
    const s = r.series[0];
    const p = r.compare?.[0];
    return (
      <StatValue
        label={label}
        value={s ? (s.total ?? sum(s.data)) : null}
        previous={p ? (p.total ?? sum(p.data)) : null}
        series={s?.data.map((x) => x.value)}
      />
    );
  }
  if (r.kind === "funnel") {
    const steps = (r as FunnelResult).results?.[0]?.steps ?? [];
    const rate = steps.at(-1)?.conversion_rate ?? null;
    return (
      <StatValue
        label={label}
        value={rate}
        format={(n) => fmtRatio(n)}
        exact={(n) => fmtRatio(n)}
      />
    );
  }
  if (r.kind === "time_heatmap") {
    // the summary line and the peak cell's value (15 §3.9)
    const seg = r.segments.find((x) => x.key === segment) ?? r.segments[0];
    const peak = seg?.cells.reduce((m, c) => Math.max(m, c[2]), 0) ?? 0;
    const line = summaryText(r, seg?.summary, {
      cycle: hourCycle(viewerLocale()),
      viewerZone: viewerZone(),
    });
    return (
      <StatValue label={label} value={seg ? peak : null} hint={line ?? undefined} delta={false} />
    );
  }
  return <StatValue label={label} value={null} hint={t("dash.stat_unsupported")} />;
}

export function StatValue({
  label,
  value,
  previous,
  series,
  format = formatKpi,
  exact = fmtNumber,
  loading,
  hint,
  delta,
}: {
  label: string;
  value?: number | null;
  previous?: number | null;
  series?: (number | null)[];
  format?: (n: number) => string;
  exact?: (n: number) => string;
  loading?: boolean;
  hint?: string;
  /** false: no delta line (a value without a previous period) */
  delta?: boolean;
}) {
  return (
    <KpiCard
      label={label}
      value={value}
      previous={previous}
      series={series}
      format={format}
      exact={exact}
      loading={loading}
      delta={delta}
      footer={
        hint && (
          <span className="truncate text-meta text-muted-foreground" title={hint}>
            {hint}
          </span>
        )
      }
    />
  );
}

function SqlTileBody({
  tile,
  insight,
  ctx,
  tick,
  height,
  asTable,
}: {
  tile: Tile;
  insight: SavedInsight;
  ctx: TileContext;
  tick: number;
  height: number;
  asTable?: boolean;
}) {
  const q = insight.query as { viz?: SqlViz; transform?: { name: string } };
  const run = useOpQuery<SqlResult>(
    "insights.run",
    {
      env_id: ctx.envId,
      id: insight.id,
      variables: ctx.sqlVariables,
      ...(ctx.variables.params ? { params: ctx.variables.params } : {}),
    },
    { staleTime: 0, refetchOnWindowFocus: false },
  );
  useTick(tick, run.refetch);
  const label = tileLabel(tile, insight);

  if (run.isError)
    return <QueryError error={run.error} retry={() => void run.refetch()} className="m-4" />;
  if (!run.data)
    return tile.type === "stat" ? (
      <StatValue label={label} loading />
    ) : (
      <ChartSkeleton height={Math.max(height - 8, 40)} />
    );
  const r = run.data;
  if (tile.type === "stat") {
    const col = r.columns.findIndex((c) => isNumericType(c.type));
    const value = col >= 0 && r.rows[0] ? Number(r.rows[0][col]) : null;
    return (
      <StatValue
        label={label}
        value={value != null && Number.isFinite(value) ? value : null}
        series={r.rows.length > 1 && col >= 0 ? r.rows.map((row) => Number(row[col])) : undefined}
        hint={col < 0 ? t("dash.stat_no_number") : undefined}
      />
    );
  }
  const viz = (tile.viz as SqlViz | undefined) ?? q.viz ?? defaultViz(r.columns, r.rows);
  const table = (
    <DataTable
      caption={label}
      columns={r.columns.map((c) => c.name)}
      rows={r.rows.slice(0, 200).map((row) => row.map((v) => (v == null ? null : cellText(v))))}
      numeric={(i) => isNumericType(r.columns[i]?.type ?? "")}
    />
  );
  return (
    <div className={cn("flex flex-col gap-3", run.isFetching && "opacity-60")}>
      {tile.type === "view" && (
        <Alert variant="info">
          <AlertDescription>
            {q.transform
              ? t("dash.view_untransformed", { name: q.transform.name })
              : t("dash.view_no_transform")}
          </AlertDescription>
        </Alert>
      )}
      {tile.type !== "view" && !asTable && vizReady(viz) ? (
        <SqlChart result={r} viz={viz} label={label} height={height - 36} timeZone={ctx.timeZone} />
      ) : (
        table
      )}
    </div>
  );
}

export function Markdown({ text, noLinks }: { text: string; noLinks?: boolean }): ReactNode {
  const html = useMarkdown(text, { links: !noLinks });
  if (!text.trim()) return <p className="text-muted-foreground text-sm">{t("dash.text_empty")}</p>;
  if (html == null)
    return (
      <p aria-busy={html === undefined || undefined} className="whitespace-pre-wrap text-body">
        {text}
      </p>
    );
  return (
    <div
      className="markdown max-w-none text-body"
      // biome-ignore lint/security/noDangerouslySetInnerHtml: sanitized by DOMPurify in renderMarkdown
      dangerouslySetInnerHTML={{ __html: html }}
    />
  );
}
