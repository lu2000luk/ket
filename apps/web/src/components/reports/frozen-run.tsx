// A frozen report run (02 §10.9): the AI summary with its validation state, then every tile as it was at run time on
// the dashboard's 12-column grid (no query runs: results come from the run's frozen document). Tiles size to their
// content up to the dashboard height (a frozen run is read, not arranged). Shared by the run page and the public
// share page.
import { CircleAlert, CircleCheck, Sparkles, TriangleAlert } from "lucide-react";
import type { CSSProperties } from "react";
import { DataTable } from "@/components/charts/chart-frame";
import type { TimeSeriesMode } from "@/components/charts/time-series";
import {
  AstStat,
  FunnelSteps,
  GAP_PX,
  HEADER_PX,
  Markdown,
  ROW_PX,
  StatValue,
  TrendsChart,
} from "@/components/dashboards/tile";
import { KindLabel } from "@/components/insights/kinds";
import { ResultView, type Viz } from "@/components/insights/result-view";
import { isShareViz, ShareChart } from "@/components/insights/share-viz";
import { Panel } from "@/components/page";
import { SqlChart } from "@/components/sql/sql-chart";
import { StatusBadge } from "@/components/status-badge";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { t } from "@/lib/i18n";
import type { FunnelResult, InsightResult, TrendsResult } from "@/lib/insights/types";
import type { FrozenTile, ReportRun } from "@/lib/reports";
import {
  cellText,
  defaultViz,
  isNumericType,
  type SqlResult,
  type Viz as SqlViz,
  vizReady,
} from "@/lib/sql";
import { cn } from "@/lib/utils";

const tilePx = (h: number) => h * ROW_PX + (h - 1) * GAP_PX;

/** The AI summary of a run, labelled as generated, with whether its numbers passed the validator. */
export function NarrativePanel({
  narrative,
  status,
}: {
  narrative: string;
  status: ReportRun["narrative_status"];
}) {
  return (
    <Panel className="flex flex-col gap-3 p-4 lg:p-5">
      <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
        <h2 className="flex items-center gap-1.5 text-section">
          <Sparkles aria-hidden className="size-4 text-muted-foreground" />
          {t("reports.summary")}
        </h2>
        {status === "validated" && (
          <StatusBadge
            tone="success"
            label={
              <span className="inline-flex items-center gap-1">
                <CircleCheck aria-hidden className="size-3.5" />
                {t("reports.validated")}
              </span>
            }
            title={t("reports.validated_title")}
          />
        )}
        {status === "fallback" && (
          <StatusBadge
            tone="warning"
            label={
              <span className="inline-flex items-center gap-1">
                <TriangleAlert aria-hidden className="size-3.5" />
                {t("reports.fallback")}
              </span>
            }
            title={t("reports.fallback_title")}
          />
        )}
        <span className="text-meta text-muted-foreground">{t("reports.generated")}</span>
      </div>
      <div className="max-w-prose">
        <Markdown text={narrative} noLinks />
      </div>
    </Panel>
  );
}

/** The tiles of a frozen run on the dashboard grid. */
export function FrozenTiles({ tiles, timeZone }: { tiles: FrozenTile[]; timeZone: string }) {
  return (
    <div className="grid grid-cols-12 items-start" style={{ gap: `${GAP_PX}px` }}>
      {tiles.map((tile) => (
        <FrozenTileView key={tile.id} tile={tile} timeZone={timeZone} />
      ))}
    </div>
  );
}

export function FrozenTileView({ tile, timeZone }: { tile: FrozenTile; timeZone: string }) {
  const title = tile.title || tile.insight_name || "";
  const style = { "--w": tile.w } as CSSProperties;
  const span = cn(
    tile.type === "stat" ? "col-span-6" : "col-span-12",
    "lg:[grid-column:span_var(--w)/span_var(--w)]",
  );
  const bodyPx = tilePx(tile.h) - HEADER_PX - GAP_PX;
  const maxBody = { maxHeight: bodyPx } as CSSProperties;

  if (tile.type === "stat" || (tile.type === "text" && !tile.title))
    return (
      <Panel
        className={cn("flex flex-col overflow-hidden", span)}
        data-stat
        style={style}
        data-tile={tile.id}
      >
        {tile.type === "text" ? (
          <div className="overflow-auto p-4" style={maxBody}>
            <Markdown text={tile.text ?? ""} />
          </div>
        ) : (
          <FrozenBody tile={tile} title={title} timeZone={timeZone} height={bodyPx} />
        )}
      </Panel>
    );

  return (
    <Panel
      className={cn("flex min-w-0 flex-col overflow-hidden", span)}
      style={style}
      data-tile={tile.id}
    >
      <header className="flex h-11 shrink-0 items-center gap-2 px-4">
        <h2 className="min-w-0 truncate text-section" title={title}>
          {title}
        </h2>
        {tile.kind && tile.w >= 4 && <KindLabel kind={tile.kind} className="shrink-0 text-meta" />}
      </header>
      <div className="overflow-auto px-4 pb-4" style={maxBody}>
        {tile.type === "text" ? (
          <Markdown text={tile.text ?? ""} />
        ) : (
          <FrozenBody tile={tile} title={title} timeZone={timeZone} height={bodyPx} />
        )}
      </div>
    </Panel>
  );
}

function FrozenBody({
  tile,
  title,
  timeZone,
  height,
}: {
  tile: FrozenTile;
  title: string;
  timeZone: string;
  height: number;
}) {
  if (tile.error)
    return (
      <div className={cn(tile.type === "stat" && "p-4")}>
        <Alert variant="error">
          <CircleAlert aria-hidden />
          <AlertTitle>{t("reports.tile_failed")}</AlertTitle>
          <AlertDescription className="break-words font-mono text-meta">
            {tile.error.message}
          </AlertDescription>
        </Alert>
      </div>
    );
  const r = tile.result;
  if (!r) return <StatValue label={title} value={null} />;
  if (Array.isArray(r.columns))
    return (
      <SqlBody
        tile={tile}
        title={title}
        result={r as unknown as SqlResult}
        timeZone={timeZone}
        height={height}
      />
    );

  const ast = r as unknown as InsightResult;
  if (tile.type === "stat") return <AstStat label={title} result={ast} />;
  const viz = { ...(tile.insight_viz as Viz | undefined), ...(tile.viz as Viz | undefined) };
  if (ast.kind === "trends" && isShareViz(viz.type))
    return <ShareChart result={ast} viz={viz} label={title} height={height - 36} />;
  if (ast.kind === "trends" && viz.type !== "number" && viz.type !== "table")
    return (
      <TrendsChart
        result={ast as TrendsResult}
        mode={(viz.type ?? "line") as TimeSeriesMode}
        height={height - 36}
      />
    );
  if (ast.kind === "funnel" && (ast as FunnelResult).results?.length)
    return <FunnelSteps result={ast as FunnelResult} />;
  return (
    <ResultView
      result={ast}
      viz={viz}
      timeZone={(ast as { timezone?: string }).timezone ?? timeZone}
    />
  );
}

function SqlBody({
  tile,
  title,
  result: r,
  timeZone,
  height,
}: {
  tile: FrozenTile;
  title: string;
  result: SqlResult;
  timeZone: string;
  height: number;
}) {
  if (tile.type === "stat") {
    const col = r.columns.findIndex((c) => isNumericType(c.type));
    const value = col >= 0 && r.rows[0] ? Number(r.rows[0][col]) : null;
    return (
      <StatValue
        label={title}
        value={value != null && Number.isFinite(value) ? value : null}
        series={r.rows.length > 1 && col >= 0 ? r.rows.map((row) => Number(row[col])) : undefined}
      />
    );
  }
  const viz =
    (tile.viz as SqlViz | undefined) ??
    (tile.insight_viz as SqlViz | undefined) ??
    defaultViz(r.columns, r.rows);
  if (tile.type !== "view" && vizReady(viz))
    return <SqlChart result={r} viz={viz} label={title} height={height - 36} timeZone={timeZone} />;
  return (
    <DataTable
      caption={title}
      columns={r.columns.map((c) => c.name)}
      rows={r.rows.slice(0, 200).map((row) => row.map((v) => (v == null ? null : cellText(v))))}
      numeric={(i) => isNumericType(r.columns[i]?.type ?? "")}
    />
  );
}
