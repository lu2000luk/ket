// Share and target vizzes of a trends insight (15 §4): pie, donut, treemap and bar list draw each series' (and
// breakdown value's) total over the range; gauge draws the first total against `viz.target` and `viz.bands`. The
// trends result becomes a small SQL-shaped table and is drawn by <SqlChart>, so insight and SQL vizzes share one
// renderer, the 12-slice "Other" rule and the option builders the server render reuses.
import { SlidersHorizontal } from "lucide-react";
import { useMemo } from "react";
import { DataTable } from "@/components/charts/chart-frame";
import { fmtNumber, fmtRatio } from "@/components/charts/format";
import { GaugeFields, SqlChart } from "@/components/sql/sql-chart";
import { Button } from "@/components/ui/button";
import { Empty, EmptyHeader, EmptyTitle } from "@/components/ui/empty";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Popover, PopoverPopup, PopoverTrigger } from "@/components/ui/popover";
import { t } from "@/lib/i18n";
import type { TrendsResult } from "@/lib/insights/types";
import type { SqlResult, Viz as SqlViz } from "@/lib/sql";
import type { Viz } from "./result-view";

export const SHARE_VIZ = ["pie", "donut", "treemap", "gauge", "bar_list"] as const;
export type ShareVizType = (typeof SHARE_VIZ)[number];

export const isShareViz = (type: string | undefined): type is ShareVizType =>
  (SHARE_VIZ as readonly string[]).includes(type ?? "");

interface Share {
  /** the series label */
  series: string;
  /** the breakdown value, "(none)" for an empty one; null without a breakdown */
  breakdown: string | null;
  value: number;
}

/** The slice name of a breakdown value: the server's `$other` and `$none` (and "") as words. */
const breakdownName = (b: string) =>
  b === "$other" ? t("chart.other") : b === "" || b === "$none" ? t("insights.none_value") : b;

/** Each shown series' total over the range (the formula's when there is one). Only the server's `total` (additive
 * maths) or a single bucket's value: summing daily unique users or averages would be wrong, so those are left out. */
export function trendShares(r: TrendsResult): Share[] {
  const shown = r.formula?.length ? r.formula : r.series;
  return shown.flatMap((s) => {
    const value =
      (s as { total?: number | null }).total ?? (s.data.length === 1 ? s.data[0].value : null);
    return value == null
      ? []
      : [
          {
            series: s.label,
            breakdown: s.breakdown == null ? null : breakdownName(s.breakdown),
            value,
          },
        ];
  });
}

/** A slice's name: "series · value", just the breakdown value when every slice is of one series. */
function labeler(shares: Share[]): (s: Share) => string {
  const one = new Set(shares.map((s) => s.series)).size === 1;
  return (s) =>
    s.breakdown == null ? s.series : one ? s.breakdown : `${s.series} · ${s.breakdown}`;
}

/** The shares as a SQL result and the SQL viz that draws them. A treemap of several series with a breakdown nests
 * breakdown values under their series; the others draw one slice per series · breakdown value, largest first. */
export function shareChart(r: TrendsResult, viz: Viz): { result: SqlResult; viz: SqlViz } {
  const shares = trendShares(r);
  const label = labeler(shares);
  const type = viz.type as ShareVizType;
  const X = t("share.series");
  const SPLIT = t("funnel.breakdown");
  // a gauge is captioned by its measure: the series it shows
  const Y = type === "gauge" && shares[0] ? label(shares[0]) : t("share.total");
  const nested =
    type === "treemap" &&
    new Set(shares.map((s) => s.series)).size > 1 &&
    shares.some((s) => s.breakdown != null);
  const rows: unknown[][] =
    type === "gauge"
      ? shares.slice(0, 1).map((s) => [label(s), s.value])
      : nested
        ? shares.map((s) => [s.series, s.breakdown ?? "", s.value])
        : shares.map((s) => [label(s), s.value]);
  return {
    result: {
      columns: nested
        ? [
            { name: X, type: "String" },
            { name: SPLIT, type: "String" },
            { name: Y, type: "Float64" },
          ]
        : [
            { name: X, type: "String" },
            { name: Y, type: "Float64" },
          ],
      rows,
      sql: "",
      meta: {},
    },
    viz: {
      type,
      ...(type === "gauge"
        ? { min: viz.min, max: viz.max, target: viz.target, bands: viz.bands }
        : { x: X, sort: "desc" as const, limit: viz.limit }),
      ...(nested ? { split: SPLIT } : {}),
      y: [Y],
      legend: viz.legend,
    },
  };
}

/** "View as table" of a share viz: each slice's total and its share of the positive total. */
export function ShareTable({ result, caption }: { result: TrendsResult; caption: string }) {
  const shares = trendShares(result);
  const label = labeler(shares);
  const sum = shares.reduce((a, s) => a + Math.max(0, s.value), 0);
  return (
    <DataTable
      caption={caption}
      columns={[t("share.series"), t("share.total"), t("share.share")]}
      rows={[...shares]
        .sort((a, b) => b.value - a.value)
        .map((s) => [
          label(s),
          fmtNumber(s.value),
          sum > 0 && s.value > 0 ? fmtRatio(s.value / sum) : null,
        ])}
    />
  );
}

/** A share viz of a trends result: the builder, tiles and shared views draw it through this. */
export function ShareChart({
  result,
  viz,
  label: name,
  height,
}: {
  result: TrendsResult;
  viz: Viz;
  label: string;
  height?: number;
}) {
  const chart = useMemo(() => shareChart(result, viz), [result, viz]);
  if (!chart.result.rows.length && (result.formula?.length || result.series.length))
    return (
      <Empty>
        <EmptyHeader>
          <EmptyTitle>{t("share.not_summable")}</EmptyTitle>
        </EmptyHeader>
      </Empty>
    );
  return <SqlChart result={chart.result} viz={chart.viz} label={name} height={height} />;
}

/** The options of a share viz in the builder: top N for the share charts, range, target and bands for a gauge. */
export function ShareVizOptions({ viz, onChange }: { viz: Viz; onChange: (v: Viz) => void }) {
  const set = (patch: Partial<Viz>) => onChange({ ...viz, ...patch });
  return (
    <Popover>
      <PopoverTrigger
        render={<Button variant="ghost" size="icon-sm" aria-label={t("viz.options")} />}
      >
        <SlidersHorizontal aria-hidden />
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-80">
        <div className="grid grid-cols-2 gap-3">
          {viz.type === "gauge" ? (
            <GaugeFields v={viz} set={set} />
          ) : (
            <Field className="w-full">
              <FieldLabel>{t("sqlc.limit")}</FieldLabel>
              <Input
                size="sm"
                type="number"
                min={1}
                placeholder={
                  viz.type === "pie" || viz.type === "donut" ? "12" : t("sqlc.limit_all")
                }
                value={viz.limit ?? ""}
                onChange={(e) => {
                  const n = Number(e.target.value);
                  set({ limit: e.target.value && n >= 1 ? Math.floor(n) : undefined });
                }}
              />
            </Field>
          )}
        </div>
      </PopoverPopup>
    </Popover>
  );
}
