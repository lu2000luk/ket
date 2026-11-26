// Relative times in lists, the absolute time on hover (DESIGN.md checklist 24).
import { formatAgo, formatDateTime } from "@/lib/i18n";
import { cn } from "@/lib/utils";

export function Ago({ iso, className }: { iso: string | null | undefined; className?: string }) {
  if (!iso) return <span className="text-muted-foreground">—</span>;
  return (
    <time
      dateTime={iso}
      title={formatDateTime(iso)}
      className={cn("whitespace-nowrap tabular-nums", className)}
    >
      {formatAgo(iso)}
    </time>
  );
}
