// Every chart's frame (08 §2.11, DESIGN.md "Charts"): title top-left, "View as table" and CSV, the timezone
// stated, a text summary the chart points to with aria-describedby, and optional actions. Canvas charts fall back
// to the table where canvas is unavailable.
import { formatCell, formats, type Table as Shaped } from "@ket/chart-render";
import { Download } from "lucide-react";
import { type ReactNode, useId, useState } from "react";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { locale, type MessageKey, t } from "@/lib/i18n";

export function ChartFrame({
  label,
  title,
  description,
  summary,
  table,
  csv,
  timeZone,
  actions,
  children,
}: {
  label: string;
  /** a visible title top-left (the legend sits under it) */
  title?: ReactNode;
  description?: ReactNode;
  summary: string;
  table: () => ReactNode;
  /** the chart's values for "Download CSV" */
  csv?: () => { columns: string[]; rows: Cell[][] };
  /** stated under the chart (DESIGN.md "Charts": timezone stated) */
  timeZone?: string;
  actions?: ReactNode;
  children: (describedBy: string) => ReactNode;
}) {
  const id = useId();
  const [asTable, setAsTable] = useState(false);
  return (
    <figure className="flex min-w-0 flex-col gap-3" aria-label={label}>
      <div className="flex min-w-0 flex-wrap items-start justify-between gap-x-4 gap-y-2">
        {title ? (
          <div className="flex min-w-0 flex-col gap-0.5">
            <figcaption className="min-w-0 break-words text-section">{title}</figcaption>
            {description && <p className="text-meta text-muted-foreground">{description}</p>}
          </div>
        ) : (
          <span />
        )}
        {/* the toolbar stays out of "as shown" PNGs (15 §6.2) */}
        <div className="flex flex-wrap items-center justify-end gap-3" data-export-skip>
          {actions}
          {csv && (
            <Button
              size="xs"
              variant="ghost"
              onClick={() => {
                const { columns, rows } = csv();
                download(`${label}.csv`, toCsv(columns, rows));
              }}
            >
              <Download aria-hidden />
              {t("chart.csv")}
            </Button>
          )}
          <Label className="flex items-center gap-2 font-normal text-meta text-muted-foreground">
            <Switch
              aria-label={t("chart.view_table")}
              checked={asTable}
              onCheckedChange={(v) => setAsTable(v)}
            />
            <span aria-hidden>{t("chart.view_table")}</span>
          </Label>
        </div>
      </div>
      <p id={id} className="sr-only">
        {summary}
      </p>
      {asTable ? table() : children(id)}
      {timeZone && (
        <p className="text-meta text-muted-foreground">{t("chart.timezone", { tz: timeZone })}</p>
      )}
    </figure>
  );
}

/** RFC 4180 CSV of a header row and value rows. */
export function toCsv(columns: string[], rows: Cell[][]): string {
  const cell = (v: Cell) => {
    const s = v == null ? "" : String(v);
    return /[",\r\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  return [columns, ...rows].map((r) => r.map(cell).join(",")).join("\r\n");
}

function download(name: string, text: string) {
  const url = URL.createObjectURL(new Blob([text], { type: "text/csv;charset=utf-8" }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name.replace(/[^\w.-]+/g, "_");
  a.click();
  URL.revokeObjectURL(url);
}

export type Cell = string | number | null | undefined;

/** A plain table of chart values (the "View as table" view and the no-canvas fallback). */
export function DataTable({
  caption,
  columns,
  rows,
  numeric = (i) => i > 0,
}: {
  caption: string;
  columns: string[];
  rows: Cell[][];
  numeric?: (col: number) => boolean;
}) {
  return (
    <div className="max-h-96 overflow-auto rounded-xl border">
      <Table aria-label={caption}>
        <TableHeader>
          <TableRow>
            {columns.map((c, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: columns are positional
              <TableHead key={`${i}-${c}`} className={numeric(i) ? "text-end" : undefined}>
                {c}
              </TableHead>
            ))}
          </TableRow>
        </TableHeader>
        <TableBody>
          {rows.map((r, i) => (
            // rows are positional (buckets, steps), so the index is their identity
            // biome-ignore lint/suspicious/noArrayIndexKey: positional rows
            <TableRow key={i}>
              {r.map((v, j) => (
                <TableCell
                  // biome-ignore lint/suspicious/noArrayIndexKey: positional cells
                  key={j}
                  className={numeric(j) ? "text-end tabular-nums" : undefined}
                >
                  {v ?? "–"}
                </TableCell>
              ))}
            </TableRow>
          ))}
        </TableBody>
      </Table>
    </div>
  );
}

const fmts = formats(locale);

/** The table shaper's labels in the dashboard's message catalogue. */
export const shapeLabel = (key: string, vars?: Record<string, string | number>) =>
  t(key as MessageKey, vars);

/** A shaped result table (@ket/chart-render, the same table every export writes) formatted for the screen. */
export function ShapedTable({
  caption = t("chart.table"),
  table,
  timeZone,
}: {
  caption?: string;
  table: Shaped;
  timeZone?: string;
}) {
  return (
    <DataTable
      caption={caption}
      columns={table.columns.map((c) => c.name)}
      rows={table.rows.map((r) => r.map((v, i) => formatCell(table.columns[i], v, fmts, timeZone)))}
      numeric={(i) => table.columns[i]?.type !== "text" && table.columns[i]?.type !== "time"}
    />
  );
}

/** Whether this browser can draw on a 2D canvas (happy-dom and some locked-down browsers cannot). */
export function canvasSupported(): boolean {
  try {
    return typeof document !== "undefined" && !!document.createElement("canvas").getContext("2d");
  } catch {
    return false;
  }
}
