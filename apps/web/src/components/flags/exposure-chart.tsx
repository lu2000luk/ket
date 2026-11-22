// Daily exposed users per variant (`flags.exposures`) as a uPlot line chart (08 §2.2) with a text summary and a
// "View as table" toggle (08 §2.11). uPlot loads lazily; where it cannot draw (no canvas) the table shows.
import { useEffect, useMemo, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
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

const COLORS = 10;

export function ExposureChart({ rows }: { rows: ExposureRow[] }) {
  const host = useRef<HTMLDivElement>(null);
  const [table, setTable] = useState(false);
  const [drawn, setDrawn] = useState(true);
  const cols = useMemo(() => columns(rows), [rows]);
  const { days, variants, series } = cols;
  const total = rows.reduce((a, r) => a + r.exposures, 0);
  const summaryId = "flag-exposure-summary";

  // biome-ignore lint/correctness/useExhaustiveDependencies: cols holds days, variants and series
  useEffect(() => {
    if (table || !host.current || days.length === 0) return;
    let plot: {
      destroy: () => void;
      setSize: (s: { width: number; height: number }) => void;
    } | null = null;
    let ro: ResizeObserver | null = null;
    let gone = false;
    void (async () => {
      try {
        const [{ default: uPlot }] = await Promise.all([
          import("uplot"),
          import("uplot/dist/uPlot.min.css"),
        ]);
        if (gone || !host.current) return;
        // no 2D canvas (tests, locked-down browsers): the table instead
        if (!document.createElement("canvas").getContext("2d")) return setDrawn(false);
        const css = getComputedStyle(document.documentElement);
        const token = (name: string) => css.getPropertyValue(name).trim() || undefined;
        const color = (i: number) => token(`--chart-${(i % COLORS) + 1}`);
        // uPlot draws axes black by default: theme them from the tokens so they read in dark mode too
        const axis = {
          stroke: token("--muted-foreground"),
          grid: { stroke: token("--border"), width: 1 },
          ticks: { stroke: token("--border"), width: 1 },
        };
        plot = new uPlot(
          {
            width: host.current.clientWidth || 800,
            height: 240,
            // days are UTC midnights: label them in UTC, not the viewer's zone
            tzDate: (ts: number) => uPlot.tzDate(new Date(ts * 1e3), "Etc/UTC"),
            series: [{}, ...variants.map((v, i) => ({ label: v, stroke: color(i), width: 2 }))],
            axes: [
              axis,
              { ...axis, values: (_u: unknown, ticks: number[]) => ticks.map(formatNumber) },
            ],
          },
          [days.map((d) => Date.parse(`${d}T00:00:00Z`) / 1000), ...series] as never,
          host.current,
        );
        const el = host.current;
        ro = new ResizeObserver(() => {
          if (el.clientWidth > 0) plot?.setSize({ width: el.clientWidth, height: 240 });
        });
        ro.observe(el);
        setDrawn(true);
      } catch {
        setDrawn(false);
      }
    })();
    return () => {
      gone = true;
      ro?.disconnect();
      plot?.destroy();
    };
  }, [table, cols]);

  if (rows.length === 0)
    return <p className="text-muted-foreground text-sm">{t("flags.no_exposures")}</p>;
  const showTable = table || !drawn;
  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-start gap-2">
        <p id={summaryId} className="min-w-0 break-words text-muted-foreground text-sm">
          {t("flags.exposure_summary", {
            total: formatNumber(total),
            days: days.length,
            variants: variants.join(", "),
          })}
        </p>
        <Button
          size="xs"
          variant="ghost"
          className="ms-auto"
          aria-pressed={showTable}
          onClick={() => setTable((x) => !x)}
        >
          {t("flags.view_table")}
        </Button>
      </div>
      {showTable ? (
        <Table aria-label={t("flags.exposures")} aria-describedby={summaryId}>
          <TableHeader>
            <TableRow>
              <TableHead>{t("flags.day")}</TableHead>
              <TableHead>{t("flags.variant")}</TableHead>
              <TableHead className="text-end">{t("flags.units")}</TableHead>
              <TableHead className="text-end">{t("flags.exposures")}</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {rows.map((r) => (
              <TableRow key={`${r.day}|${r.variant}`}>
                <TableCell>{r.day}</TableCell>
                <TableCell className="font-mono">{r.variant}</TableCell>
                <TableCell className="text-end tabular-nums">{formatNumber(r.units)}</TableCell>
                <TableCell className="text-end tabular-nums">{formatNumber(r.exposures)}</TableCell>
              </TableRow>
            ))}
          </TableBody>
        </Table>
      ) : (
        <div
          ref={host}
          className="min-w-0 overflow-hidden"
          role="img"
          aria-label={t("flags.exposures")}
          aria-describedby={summaryId}
        />
      )}
    </div>
  );
}
