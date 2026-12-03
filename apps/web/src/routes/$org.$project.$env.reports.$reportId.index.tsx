// `/reports/$reportId` (02 §10.9, #157): one report, Sentry-like: the runs table (each run opens its frozen results)
// in the main column and a 320px sidebar of facts (source, schedule, timezone, window, delivery, AI summary). Run now
// is the primary action; edit opens the sheet; pause/resume and delete sit in the menu. Running runs poll.

import { useInfiniteQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Ellipsis, Pause, Pencil, Play, Trash2, Zap } from "lucide-react";
import { type ReactNode, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { WithIcon } from "@/components/icons/entity-icon";
import { insightHref } from "@/components/insights/area";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { Page, PageHeader, Panel, Section } from "@/components/page";
import { Ago, RunStatus } from "@/components/reports/bits";
import { ReportExportMenu } from "@/components/reports/export-menu";
import { KIND_ICON, ReportEditor } from "@/components/reports/report-editor";
import { EmptyState, NoAccess, NotFound, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { ApiError, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import type { Dashboard } from "@/lib/dashboards";
import { formatDateTime, formatNumber, t } from "@/lib/i18n";
import type { SavedInsight } from "@/lib/insights/types";
import {
  deliveryLabel,
  describeCron,
  type Report,
  type ReportRun,
  windowLabel,
  windowRange,
} from "@/lib/reports";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/reports/$reportId/")({
  component: ReportPage,
});

type RunsPage = { runs: ReportRun[]; next: string | null };

function ReportPage() {
  const { org, project, env } = Route.useRouteContext();
  const { reportId } = Route.useParams();
  const navigate = useNavigate();
  const api = useApi();
  const qc = useQueryClient();
  const [editing, setEditing] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canRead = can(project, "insights:read");
  const canWrite = can(project, "insights:write");
  const projectTz = project.timezone;
  const report = useOpQuery<Report>(
    "reports.get",
    { env_id: env.id, id: reportId },
    { enabled: canRead },
  );
  const runsInput = { env_id: env.id, id: reportId, limit: 50 };
  const runs = useInfiniteQuery({
    queryKey: ["report_runs.list", runsInput, "pages"],
    enabled: canRead,
    queryFn: ({ pageParam, signal }) =>
      api.op<RunsPage>(
        "report_runs.list",
        { ...runsInput, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
    // a run in progress finishes in seconds: poll until none is left
    refetchInterval: (q) =>
      q.state.data?.pages.some((p) => p.runs.some((r) => r.status === "running")) ? 3000 : false,
  });
  const refreshRuns = () => {
    void qc.invalidateQueries({ queryKey: ["report_runs.list"] });
    void qc.invalidateQueries({ queryKey: ["reports.get"] });
  };
  const runNow = useOpMutation("reports.run_now", {
    onSuccess: () => {
      toast.success(t("reports.run_started"));
      refreshRuns();
    },
    onError: (e) => toast.error(e),
  });
  const update = useOpMutation<Report>("reports.update", { onError: (e) => toast.error(e) });
  const del = useOpMutation("reports.delete", {
    onSuccess: () => {
      toast.success(t("reports.deleted"));
      void navigate({ href: `${base}/reports` });
    },
    onError: (e) => toast.error(e),
  });

  if (!canRead) return <NoAccess />;
  if (report.isError)
    return report.error instanceof ApiError && report.error.status === 404 ? (
      <NotFound />
    ) : (
      <Page>
        <QueryError error={report.error} retry={() => report.refetch()} />
      </Page>
    );
  if (!report.data) return <PageSkeleton />;
  const r = report.data;
  const rows = runs.data?.pages.flatMap((p) => p.runs);
  const runHref = (run: ReportRun) => `${base}/reports/${r.id}/runs/${run.id}`;

  const columns: Column<ReportRun>[] = [
    {
      id: "ran",
      header: t("reports.ran"),
      className: "min-w-44",
      cell: (run) => (
        <Link
          to={runHref(run) as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium tabular-nums" title={formatDateTime(run.ran_at)}>
            <Ago at={run.ran_at} />
          </span>
          <span className="truncate text-meta text-muted-foreground">
            {run.trigger === "manual" ? t("reports.trigger_manual") : t("reports.trigger_schedule")}
          </span>
        </Link>
      ),
    },
    {
      id: "window",
      header: t("reports.window"),
      className: "w-52",
      title: (run) => run.summary.window,
      cell: (run) => (
        <span className="truncate tabular-nums">
          {windowRange(run.window_from, run.window_to, r.schedule.timezone ?? projectTz) ??
            run.summary.window ??
            "—"}
        </span>
      ),
    },
    {
      id: "status",
      header: t("reports.status"),
      className: "w-44",
      cell: (run) => (
        <span className="flex items-center gap-2">
          <RunStatus run={run} />
          {run.shared && <StatusBadge tone="brand" label={t("reports.shared_badge")} />}
        </span>
      ),
    },
    {
      id: "tiles",
      header: t("reports.tiles"),
      numeric: true,
      defaultHidden: true,
      className: "w-20",
      cell: (run) => (run.summary.tiles == null ? "—" : formatNumber(run.summary.tiles)),
    },
    {
      id: "sent",
      header: t("reports.sent"),
      numeric: true,
      className: "w-24",
      cell: (run) => {
        const total = run.deliveries.length;
        if (!total) return <span className="text-muted-foreground">—</span>;
        const sent = run.deliveries.filter((d) => d.status === "sent").length;
        return (
          <span className={sent < total ? "text-destructive-foreground" : undefined}>
            {t("reports.sent_n", { sent, total })}
          </span>
        );
      },
    },
  ];

  const toggle = () =>
    update.mutate(
      { env_id: env.id, id: r.id, enabled: !r.enabled },
      {
        onSuccess: () =>
          toast.success(
            t(r.enabled ? "reports.paused_toast" : "reports.resumed_toast", { name: r.name }),
          ),
      },
    );

  return (
    <Page>
      <PageHeader
        breadcrumb={[{ label: t("nav.reports"), href: `${base}/reports` }, { label: r.name }]}
        title={r.name}
        description={r.description ?? undefined}
        meta={
          <>
            {r.enabled ? (
              <StatusBadge status="active" label={t("reports.f_enabled")} />
            ) : (
              <StatusBadge status="paused" label={t("reports.paused")} />
            )}
            <span>{describeCron(r.schedule.cron)}</span>
            {r.enabled && r.next_run_at && (
              <span>
                {t("reports.next_run")} <Ago at={r.next_run_at} />
              </span>
            )}
          </>
        }
        actions={
          <>
            {r.last_run && r.last_run.status !== "running" && (
              <ReportExportMenu envId={env.id} reportId={r.id} />
            )}
            {canWrite && (
              <>
                <Button variant="outline" onClick={() => setEditing(true)}>
                  <Pencil aria-hidden />
                  {t("reports.edit")}
                </Button>
                <Button
                  loading={runNow.isPending}
                  onClick={() => runNow.mutate({ env_id: env.id, id: r.id })}
                >
                  <Zap aria-hidden />
                  {t("reports.run_now")}
                </Button>
                <Menu>
                  <MenuTrigger
                    render={
                      <Button
                        variant="ghost"
                        size="icon"
                        aria-label={t("reports.actions_for", { name: r.name })}
                      />
                    }
                  >
                    <Ellipsis aria-hidden />
                  </MenuTrigger>
                  <MenuPopup align="end">
                    <MenuItem onClick={toggle}>
                      {r.enabled ? <Pause aria-hidden /> : <Play aria-hidden />}
                      {r.enabled ? t("reports.pause") : t("reports.resume")}
                    </MenuItem>
                    <MenuSeparator />
                    <MenuItem variant="destructive" onClick={() => setDeleting(true)}>
                      <Trash2 aria-hidden />
                      {t("reports.delete")}
                    </MenuItem>
                  </MenuPopup>
                </Menu>
              </>
            )}
          </>
        }
      />
      <div className="grid min-w-0 gap-6 lg:grid-cols-[minmax(0,1fr)_320px]">
        <Section title={t("reports.runs")} description={t("reports.runs_body")}>
          {runs.isError ? (
            <QueryError error={runs.error} retry={() => runs.refetch()} className="" />
          ) : (
            <DataGrid
              id="report-runs"
              label={t("reports.runs")}
              columns={columns}
              rows={rows}
              rowKey={(run) => run.id}
              loading={runs.isPending}
              onOpen={(run) => void navigate({ href: runHref(run) })}
              empty={
                <EmptyState
                  title={t("reports.runs_empty")}
                  description={t("reports.runs_empty_body")}
                  action={
                    canWrite && (
                      <Button
                        variant="outline"
                        size="sm"
                        onClick={() => runNow.mutate({ env_id: env.id, id: r.id })}
                      >
                        <Zap aria-hidden />
                        {t("reports.run_now")}
                      </Button>
                    )
                  }
                />
              }
              paging={runs}
            />
          )}
        </Section>
        <ReportFacts report={r} base={base} projectId={project.id} projectTz={project.timezone} />
      </div>

      <ReportEditor
        open={editing}
        report={r}
        envId={env.id}
        projectId={project.id}
        projectTz={project.timezone}
        onClose={() => setEditing(false)}
      />
      <ConfirmDialog
        open={deleting}
        title={t("reports.delete_title", { name: r.name })}
        body={t("reports.delete_body")}
        action={t("reports.delete")}
        onClose={() => setDeleting(false)}
        onConfirm={() => del.mutate({ env_id: env.id, id: r.id })}
      />
    </Page>
  );
}

function ReportFacts({
  report: r,
  base,
  projectId,
  projectTz,
}: {
  report: Report;
  base: string;
  projectId: string;
  projectTz: string;
}) {
  const dashboards = useOpQuery<{ dashboards: Dashboard[] }>("dashboards.list", {
    project_id: projectId,
    limit: 200,
  });
  const insights = useOpQuery<{ insights: SavedInsight[] }>("insights.list", {
    project_id: projectId,
  });
  const source =
    "dashboard" in r.source ? (
      (() => {
        const id = r.source.dashboard;
        const d = dashboards.data?.dashboards.find((x) => x.id === id);
        return (
          <Link to={`${base}/dashboards/${id}` as "/"} className="flex min-w-0 hover:underline">
            <WithIcon icon={d?.icon} kind="dashboard">
              {d?.name ?? id}
            </WithIcon>
          </Link>
        );
      })()
    ) : (
      <ul className="flex flex-col gap-1">
        {r.source.insights.map((id) => {
          const i = insights.data?.insights.find((x) => x.id === id);
          return (
            <li key={id} className="min-w-0 truncate">
              {i ? (
                <Link to={insightHref(base, i) as "/"} className="flex min-w-0 hover:underline">
                  <WithIcon icon={i.icon} kind="insight">
                    {i.name}
                  </WithIcon>
                </Link>
              ) : (
                <span className="font-mono text-meta">{id}</span>
              )}
            </li>
          );
        })}
      </ul>
    );

  return (
    <aside className="flex min-w-0 flex-col gap-3">
      <h2 className="text-section">{t("reports.details")}</h2>
      <Panel>
        <dl className="flex flex-col divide-y">
          <Fact
            label={
              "dashboard" in r.source ? t("reports.source_dashboard") : t("reports.source_insights")
            }
          >
            {source}
          </Fact>
          <Fact label={t("reports.schedule")}>
            <span>{describeCron(r.schedule.cron)}</span>
            <span className="font-mono text-meta text-muted-foreground">{r.schedule.cron}</span>
          </Fact>
          <Fact label={t("reports.timezone")}>
            {r.schedule.timezone ?? t("reports.timezone_project", { tz: projectTz })}
          </Fact>
          <Fact label={t("reports.covers")}>{windowLabel(r.params ?? {})}</Fact>
          <Fact label={t("reports.next_run")}>
            {r.enabled ? (
              r.next_run_at ? (
                <span className="tabular-nums">{formatDateTime(r.next_run_at)}</span>
              ) : (
                "—"
              )
            ) : (
              <StatusBadge status="paused" label={t("reports.paused")} />
            )}
          </Fact>
          <Fact label={t("reports.delivery")}>
            {r.delivery.length ? (
              <ul className="flex flex-col gap-1">
                {r.delivery.map((d, i) => (
                  <li
                    // biome-ignore lint/suspicious/noArrayIndexKey: deliveries are positional
                    key={i}
                    className="flex min-w-0 items-center gap-1.5 [&_svg]:size-3.5 [&_svg]:shrink-0 [&_svg]:text-muted-foreground"
                  >
                    {KIND_ICON[d.kind]}
                    <span className="truncate" title={d.to?.join(", ")}>
                      {deliveryLabel(d)}
                    </span>
                  </li>
                ))}
              </ul>
            ) : (
              <span className="text-muted-foreground">{t("reports.no_delivery")}</span>
            )}
          </Fact>
          <Fact label={t("reports.narrative")}>
            {r.narrative ? t("reports.narrative_on") : t("reports.narrative_off")}
          </Fact>
        </dl>
      </Panel>
    </aside>
  );
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-1 px-4 py-3">
      <dt className="text-meta text-muted-foreground">{label}</dt>
      <dd className="flex min-w-0 flex-col gap-0.5 text-body">{children}</dd>
    </div>
  );
}
