// Every chart's frame (08 §2.11): a "View as table" toggle, a text summary the chart points to with
// aria-describedby, and optional actions. Canvas charts fall back to the table where canvas is unavailable.
import { type ReactNode, useId, useState } from "react";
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
import { t } from "@/lib/i18n";

export function ChartFrame({
  label,
  summary,
  table,
  actions,
  children,
}: {
  label: string;
  summary: string;
  table: () => ReactNode;
  actions?: ReactNode;
  children: (describedBy: string) => ReactNode;
}) {
  const id = useId();
  const [asTable, setAsTable] = useState(false);
  return (
    <figure className="flex min-w-0 flex-col gap-2" aria-label={label}>
      <div className="flex items-center justify-end gap-3">
        {actions}
        <Label className="flex items-center gap-2 font-normal text-muted-foreground text-sm">
          <Switch
            aria-label={t("chart.view_table")}
            checked={asTable}
            onCheckedChange={(v) => setAsTable(v)}
          />
          <span aria-hidden>{t("chart.view_table")}</span>
        </Label>
      </div>
      <p id={id} className="sr-only">
        {summary}
      </p>
      {asTable ? table() : children(id)}
    </figure>
  );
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
    <div className="max-h-96 overflow-auto rounded-lg border">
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

/** Whether this browser can draw on a 2D canvas (happy-dom and some locked-down browsers cannot). */
export function canvasSupported(): boolean {
  try {
    return typeof document !== "undefined" && !!document.createElement("canvas").getContext("2d");
  } catch {
    return false;
  }
}
