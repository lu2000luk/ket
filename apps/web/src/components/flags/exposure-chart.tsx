// Daily exposed users per variant (`flags.exposures`) on the shared chart frame (DESIGN.md "Charts"): one line per
// variant in palette order, horizontal gridlines only, the text summary, "View as table", CSV and the timezone (days
// are UTC midnights).
import type { ReactNode } from "react";
import { ChartFrame, DataTable } from "@/components/charts/chart-frame";
import type { Columns } from "@/components/charts/data";
import { TimeSeries } from "@/components/charts/time-series";
import { EmptyState } from "@/components/states";
import { formatNumber, t } from "@/lib/i18n";

export interface ExposureRow {
  day: string;
  variant: string;
  units: number;
  exposures: number;
}

/** Columnar `[days, ...units per variant]` with a 0 for a variant without exposures that day. */
export function columns(rows: ExposureRow[]) {
  const days = [...new Set(rows.map((r) => r.day))].sort();
  const variants = [...new Set(rows.map((r) => r.variant))].sort();
  const at = new Map(rows.map((r) => [`${r.day}|${r.variant}`, r]));
  return {
    days,
    variants,
    series: variants.map((v) => days.map((d) => at.get(`${d}|${v}`)?.units ?? 0)),
  };
}

export function ExposureChart({
  rows,
  title,
  description,
  actions,
}: {
  rows: ExposureRow[];
  title?: ReactNode;
  description?: ReactNode;
  actions?: ReactNode;
}) {
  const { days, variants, series } = columns(rows);
  const total = rows.reduce((a, r) => a + r.exposures, 0);
  const cols: Columns = {
    xs: days.map((d) => Date.parse(`${d}T00:00:00Z`) / 1000),
    ys: series,
    labels: variants,
  };
  const head = [t("flags.day"), t("flags.variant"), t("flags.units"), t("flags.exposures")];
  const body = () => rows.map((r) => [r.day, r.variant, r.units, r.exposures]);

  return (
    <ChartFrame
      label={t("flags.exposures")}
      title={title}
      description={description}
      actions={actions}
      timeZone="UTC"
      summary={t("flags.exposure_summary", {
        total: formatNumber(total),
        days: days.length,
        variants: variants.join(", "),
      })}
      csv={() => ({ columns: head, rows: body() })}
      table={() => (
        <DataTable
          caption={t("flags.exposures")}
          columns={head}
          rows={body().map((r) => r.map((v) => (typeof v === "number" ? formatNumber(v) : v)))}
          numeric={(i) => i > 1}
        />
      )}
    >
      {(describedBy) =>
        rows.length === 0 ? (
          <EmptyState title={t("flags.no_exposures")} description={t("flags.no_exposures_body")} />
        ) : (
          <TimeSeries
            cols={cols}
            height={240}
            label={t("flags.exposures")}
            describedBy={describedBy}
            format={formatNumber}
            interval="day"
            timeZone="UTC"
          />
        )
      }
    </ChartFrame>
  );
}
