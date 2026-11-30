// A `field -> [from, to]` change map (flags.diff, flags.dry_run) as a table.

import { JsonInspector } from "@/components/ui/json-inspector";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { t } from "@/lib/i18n";

/** One side of a change: objects and arrays as a tree, everything else as text in the side's tone. */
function Side({ v, tone, label }: { v: unknown; tone: string; label: string }) {
  if (v !== null && typeof v === "object")
    return <JsonInspector value={v} label={label} framed={false} expandDepth={1} />;
  return (
    <pre
      className={`max-h-48 max-w-md overflow-auto whitespace-pre-wrap font-mono text-xs ${tone}`}
    >
      {v === null || v === undefined ? "—" : typeof v === "string" ? v : String(v)}
    </pre>
  );
}

export function DiffView({
  changes,
  label,
  fromLabel = t("flags.diff_from"),
  toLabel = t("flags.diff_to"),
}: {
  changes: Record<string, unknown> | undefined;
  label: string;
  fromLabel?: string;
  toLabel?: string;
}) {
  const rows = Object.entries(changes ?? {});
  if (rows.length === 0)
    return <p className="text-muted-foreground text-sm">{t("flags.diff_none")}</p>;
  return (
    <Table aria-label={label}>
      <TableHeader>
        <TableRow>
          <TableHead>{t("flags.diff_field")}</TableHead>
          <TableHead>{fromLabel}</TableHead>
          <TableHead>{toLabel}</TableHead>
        </TableRow>
      </TableHeader>
      <TableBody>
        {rows.map(([field, pair]) => {
          const [a, b] = Array.isArray(pair) ? pair : [undefined, pair];
          return (
            <TableRow key={field}>
              <TableCell className="align-top font-mono">{field}</TableCell>
              <TableCell className="max-w-md align-top">
                <Side v={a} tone="text-destructive-foreground" label={`${field} ${fromLabel}`} />
              </TableCell>
              <TableCell className="max-w-md align-top">
                <Side v={b} tone="text-success-foreground" label={`${field} ${toLabel}`} />
              </TableCell>
            </TableRow>
          );
        })}
      </TableBody>
    </Table>
  );
}
