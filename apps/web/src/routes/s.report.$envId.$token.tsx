// `/s/report/$envId/$token` (08 §2.14, 02 §10.9): the public read-only page of a shared report run. A stripped shell
// (no nav, no agent, no command palette, no session needed): the run's frozen summary and tiles from the public
// `report_runs.view`; an unknown, expired or revoked link reads as one "not valid" state.
import { createFileRoute } from "@tanstack/react-router";
import { Eye } from "lucide-react";
import { useEffect } from "react";
import { loadMarkdown } from "@/components/git/highlight";
import { FrozenTiles, NarrativePanel } from "@/components/reports/frozen-run";
import { EmptyState, PageSkeleton, QueryError } from "@/components/states";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatDateTime, t } from "@/lib/i18n";
import { type Frozen, type ReportRun, windowRange } from "@/lib/reports";

export const Route = createFileRoute("/s/report/$envId/$token")({
  head: () => ({ meta: [{ title: `${t("reports.public_label")} · Ket` }] }),
  component: SharedReport,
});

type Shared = {
  run: Pick<ReportRun, "id" | "status" | "ran_at" | "narrative" | "narrative_status">;
  frozen: Frozen | null;
};

function SharedReport() {
  // before the answer: the summary is never shown as plain text first
  useEffect(() => void loadMarkdown().catch(() => {}), []);
  const { envId, token } = Route.useParams();
  const view = useOpQuery<Shared>(
    "report_runs.view",
    { env_id: envId, token },
    { retry: false, refetchOnWindowFocus: false, staleTime: Number.POSITIVE_INFINITY },
  );

  return (
    <div className="flex min-h-dvh flex-col bg-background text-foreground">
      <header className="flex h-12 shrink-0 items-center gap-3 border-b bg-sidebar px-4 lg:px-6">
        <span className="font-semibold text-section tracking-tight">Ket</span>
        <span aria-hidden className="h-4 w-px bg-border" />
        <span className="text-meta text-muted-foreground">{t("reports.public_label")}</span>
        <span className="ms-auto inline-flex items-center gap-1.5 text-meta text-muted-foreground">
          <Eye aria-hidden className="size-3.5" />
          {t("reports.public_readonly")}
        </span>
      </header>
      <main id="main" className="flex min-w-0 flex-1 flex-col gap-6 p-4 lg:p-6">
        {view.isError ? (
          view.error instanceof ApiError && view.error.status === 404 ? (
            <div className="flex flex-1 items-center justify-center">
              <EmptyState
                variant="error"
                level={1}
                title={t("reports.public_gone")}
                description={t("reports.public_gone_body")}
              />
            </div>
          ) : (
            <QueryError error={view.error} retry={() => view.refetch()} />
          )
        ) : !view.data ? (
          <PageSkeleton />
        ) : (
          <Body data={view.data} />
        )}
      </main>
    </div>
  );
}

function Body({ data: { run, frozen } }: { data: Shared }) {
  if (!frozen)
    return (
      <EmptyState
        variant="error"
        level={1}
        title={t("reports.public_gone")}
        description={t("reports.public_gone_body")}
      />
    );
  return (
    <>
      <header className="flex min-w-0 flex-col gap-1">
        <h1 className="min-w-0 break-words text-title">{frozen.report.name}</h1>
        <p className="text-body text-muted-foreground tabular-nums">
          {windowRange(frozen.window.from, frozen.window.to, frozen.timezone) ??
            frozen.window.label}
        </p>
        {frozen.report.description && (
          <p className="max-w-prose text-body text-muted-foreground">{frozen.report.description}</p>
        )}
      </header>
      {run.narrative && <NarrativePanel narrative={run.narrative} status={run.narrative_status} />}
      <FrozenTiles tiles={frozen.tiles} timeZone={frozen.timezone} />
      <footer className="text-meta text-muted-foreground tabular-nums">
        {t("reports.public_footer", { date: formatDateTime(run.ran_at), tz: frozen.timezone })}
      </footer>
    </>
  );
}
