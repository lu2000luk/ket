// A SQL result as a chart on the shared chart components (DESIGN.md "Charts": palette order, horizontal gridlines,
// tooltip on every series): a time x column draws a <TimeSeries>, any other x column a <BarList> of its first y.
import { useMemo } from "react";
import { BarList } from "@/components/charts/bar-list";
import { TimeSeries } from "@/components/charts/time-series";
import { t } from "@/lib/i18n";
import { chartData, type SqlResult, type Viz } from "@/lib/sql";

export function SqlChart({
  result,
  viz,
  label,
  height = 300,
  timeZone,
}: {
  result: SqlResult;
  viz: Viz;
  label: string;
  height?: number;
  timeZone?: string;
}) {
  const data = useMemo(() => chartData(result, viz), [result, viz]);
  const names = viz.y ?? [];
  if (data.xs.length === 0 || names.length === 0)
    return <p className="py-8 text-center text-muted-foreground text-sm">{t("sql.no_rows")}</p>;
  return data.time ? (
    <TimeSeries
      cols={{ xs: data.xs, ys: data.ys, labels: names }}
      mode={viz.type === "bar" ? "bar" : "line"}
      height={height}
      label={label}
      timeZone={timeZone}
    />
  ) : (
    <div className="max-h-[28rem] overflow-auto">
      <BarList
        label={label}
        rows={data.labels.map((l, i) => ({ label: l, value: data.ys[0]?.[i] ?? null }))}
      />
    </div>
  );
}
