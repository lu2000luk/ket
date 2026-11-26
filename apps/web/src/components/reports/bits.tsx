// Small shared pieces of the report pages: relative times with the absolute one on hover, a run's status badge.
import { StatusBadge } from "@/components/status-badge";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import type { ReportRun } from "@/lib/reports";

export function Ago({ at, empty }: { at: string | null | undefined; empty?: string }) {
  if (!at) return <span className="text-muted-foreground">{empty ?? t("reports.never")}</span>;
  return (
    <time dateTime={at} title={formatDateTime(at)} className="tabular-nums">
      {formatAgo(at)}
    </time>
  );
}

export function RunStatus({ run }: { run: Pick<ReportRun, "status"> }) {
  return <StatusBadge status={run.status} />;
}
