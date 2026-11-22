// A `field -> [from, to]` change map (flags.diff, flags.dry_run) as a table.
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { t } from "@/lib/i18n";

const show = (v: unknown) =>
  v === null || v === undefined ? "—" : typeof v === "string" ? v : JSON.stringify(v, null, 2);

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
              <TableCell className="align-top">
                <pre className="max-h-48 max-w-md overflow-auto whitespace-pre-wrap font-mono text-xs text-destructive-foreground">
                  {show(a)}
                </pre>
              </TableCell>
              <TableCell className="align-top">
                <pre className="max-h-48 max-w-md overflow-auto whitespace-pre-wrap font-mono text-xs text-success-foreground">
                  {show(b)}
                </pre>
              </TableCell>
            </TableRow>
          );
        })}
      </TableBody>
    </Table>
  );
}
