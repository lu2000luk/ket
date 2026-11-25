// `/reports` (02 §10.9, #157): the environment's scheduled reports in one table (what each freezes, when it runs, the
// window it covers, where it goes, its latest run and the next one), search in the URL, row opens the report; the
// row menu runs it now, pauses or resumes it (optimistic, rolled back on error), edits or deletes it.
import { useInfiniteQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Ellipsis, Pause, Pencil, Play, Plus, Trash2, Zap } from "lucide-react";
import { useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { areaTabs } from "@/components/insights/area";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { Page, PageHeader } from "@/components/page";
import { Ago, RunStatus } from "@/components/reports/bits";
import { KIND_ICON, ReportEditor } from "@/components/reports/report-editor";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { useApi, useOpMutation, useOpQuery } from "@/lib/api";
import type { Dashboard } from "@/lib/dashboards";
import { t } from "@/lib/i18n";
import { deliveryLabel, describeCron, type Report, windowLabel } from "@/lib/reports";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/reports/")({
  // `?new=1` opens the New report sheet (a deep link, e.g. from the command palette)
  validateSearch: (s: Record<string, unknown>): { search?: string; new?: 1 } => ({
    ...(typeof s.search === "string" && s.search ? { search: s.search } : {}),
    ...(s.new === 1 || s.new === "1" ? { new: 1 as const } : {}),
  }),
  component: ReportsList,
});

type Page_ = { reports: Report[]; next: string | null };

function ReportsList() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const api = useApi();
  const qc = useQueryClient();
  const [search, setSearch] = useUrlFilter("search");
  const { new: startNew } = Route.useSearch();
  const [editing, setEditing] = useState<{ report: Report | null } | null>(
    startNew && can(project, "insights:write") ? { report: null } : null,
  );
  const [deleting, setDeleting] = useState<Report | null>(null);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canRead = can(project, "insights:read");
  const canWrite = can(project, "insights:write");
  const input = { env_id: env.id, limit: 100 };
  const key = ["reports.list", input, "pages"];
  const list = useInfiniteQuery({
    queryKey: key,
    enabled: canRead,
    queryFn: ({ pageParam, signal }) =>
      api.op<Page_>(
        "reports.list",
        { ...input, ...(pageParam ? { after: pageParam } : {}) },
        { signal },
      ),
    initialPageParam: null as string | null,
    getNextPageParam: (p) => p.next,
  });
  const dashboards = useOpQuery<{ dashboards: Dashboard[] }>(
    "dashboards.list",
    { project_id: project.id, limit: 200 },
    { enabled: canRead },
  );
  const dashName = new Map((dashboards.data?.dashboards ?? []).map((d) => [d.id, d.name]));
  const update = useOpMutation<Report>("reports.update");
  const runNow = useOpMutation("reports.run_now", {
    onSuccess: () => toast.success(t("reports.run_started")),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("reports.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("reports.deleted"));
    },
    onError: (e) => toast.error(e),
  });

  if (!canRead) return <NoAccess />;
  const open = (r: Report) => void navigate({ href: `${base}/reports/${r.id}` });
  const needle = (search ?? "").trim().toLowerCase();
  const rows = (list.data?.pages.flatMap((p) => p.reports) ?? []).filter(
    (r) =>
      !needle ||
      r.name.toLowerCase().includes(needle) ||
      r.description?.toLowerCase().includes(needle),
  );

  // pause / resume: optimistic in the cached pages, rolled back when the server refuses
  const toggle = (r: Report) => {
    const prev = qc.getQueryData(key);
    qc.setQueryData(
      key,
      (d: { pages: Page_[] } | undefined) =>
        d && {
          ...d,
          pages: d.pages.map((p) => ({
            ...p,
            reports: p.reports.map((x) => (x.id === r.id ? { ...x, enabled: !r.enabled } : x)),
          })),
        },
    );
    update.mutate(
      { env_id: env.id, id: r.id, enabled: !r.enabled },
      {
        onSuccess: () =>
          toast.success(
            t(r.enabled ? "reports.paused_toast" : "reports.resumed_toast", { name: r.name }),
          ),
        onError: (e) => {
          qc.setQueryData(key, prev);
          toast.error(e);
        },
      },
    );
  };

  const sourceLine = (r: Report) =>
    "dashboard" in r.source
      ? `${t("reports.source_dashboard")} · ${dashName.get(r.source.dashboard) ?? t("reports.source_missing")}`
      : t("reports.source_insights_n", { n: r.source.insights.length });

  const columns: Column<Report>[] = [
    {
      id: "name",
      header: t("reports.name"),
      className: "min-w-48",
      title: (r) => r.description ?? r.name,
      cell: (r) => (
        <Link
          to={`${base}/reports/${r.id}` as "/"}
          className="flex min-w-0 flex-col outline-none hover:underline focus-visible:underline"
        >
          <span className="truncate font-medium">{r.name}</span>
          <span className="truncate text-meta text-muted-foreground">{sourceLine(r)}</span>
        </Link>
      ),
    },
    {
      id: "schedule",
      header: t("reports.schedule"),
      className: "w-56",
      title: (r) => r.schedule.cron,
      cell: (r) => (
        <span className="flex min-w-0 flex-col">
          <span className="truncate">{describeCron(r.schedule.cron)}</span>
          <span className="truncate text-meta text-muted-foreground">
            {windowLabel(r.params ?? {})} · {r.schedule.timezone ?? project.timezone}
          </span>
        </span>
      ),
    },
    {
      id: "delivery",
      header: t("reports.delivery"),
      className: "w-24",
      title: (r) => r.delivery.map(deliveryLabel).join("\n") || undefined,
      cell: (r) =>
        r.delivery.length ? (
          <span className="flex items-center gap-1.5 text-muted-foreground [&_svg]:size-3.5">
            {r.delivery.slice(0, 4).map((d, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: deliveries are positional
              <span key={i} aria-label={deliveryLabel(d)} role="img">
                {KIND_ICON[d.kind]}
              </span>
            ))}
            {r.delivery.length > 4 && (
              <span className="text-meta tabular-nums">+{r.delivery.length - 4}</span>
            )}
          </span>
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "last",
      header: t("reports.last_run"),
      className: "w-44",
      cell: (r) =>
        r.last_run ? (
          <Link
            to={`${base}/reports/${r.id}/runs/${r.last_run.id}` as "/"}
            className="flex items-center gap-2 rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring"
          >
            <RunStatus run={r.last_run} />
            <Ago at={r.last_run.ran_at} />
          </Link>
        ) : (
          <span className="text-muted-foreground">{t("reports.never")}</span>
        ),
    },
    {
      id: "next",
      header: t("reports.next_run"),
      className: "w-32",
      cell: (r) =>
        r.enabled ? (
          <Ago at={r.next_run_at} empty="—" />
        ) : (
          <StatusBadge status="paused" label={t("reports.paused")} />
        ),
    },
    ...(canWrite
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("reports.actions")}</span>,
            label: t("reports.actions"),
            hideable: false,
            className: "w-12 text-end",
            cell: (r: Report) => (
              <Menu>
                <MenuTrigger
                  render={
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label={t("reports.actions_for", { name: r.name })}
                    />
                  }
                >
                  <Ellipsis aria-hidden />
                </MenuTrigger>
                <MenuPopup align="end">
                  <MenuItem onClick={() => runNow.mutate({ env_id: env.id, id: r.id })}>
                    <Zap aria-hidden />
                    {t("reports.run_now")}
                  </MenuItem>
                  <MenuItem onClick={() => toggle(r)}>
                    {r.enabled ? <Pause aria-hidden /> : <Play aria-hidden />}
                    {r.enabled ? t("reports.pause") : t("reports.resume")}
                  </MenuItem>
                  <MenuItem onClick={() => setEditing({ report: r })}>
                    <Pencil aria-hidden />
                    {t("reports.edit")}
                  </MenuItem>
                  <MenuSeparator />
                  <MenuItem variant="destructive" onClick={() => setDeleting(r)}>
                    <Trash2 aria-hidden />
                    {t("reports.delete")}
                  </MenuItem>
                </MenuPopup>
              </Menu>
            ),
          },
        ]
      : []),
  ];

  const newButton = (variant: "default" | "outline") => (
    <Button variant={variant} onClick={() => setEditing({ report: null })}>
      <Plus aria-hidden />
      {t("reports.new")}
    </Button>
  );

  return (
    <Page>
      <PageHeader
        title={t("nav.reports")}
        description={t("reports.subtitle")}
        tabs={areaTabs(base)}
        actions={canWrite && newButton("default")}
      />
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="reports"
          label={t("nav.reports")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(r) => r.id}
          loading={list.isPending}
          onOpen={open}
          toolbar={
            <FilterBar className="flex-1" filters={[]}>
              <Input
                type="search"
                size="sm"
                aria-label={t("reports.search_placeholder")}
                placeholder={t("reports.search_placeholder")}
                className="w-64 max-w-full"
                value={search ?? ""}
                onChange={(e) => setSearch(e.target.value || undefined)}
              />
            </FilterBar>
          }
          empty={
            needle ? (
              <EmptyState
                variant="no-results"
                title={t("reports.none_match")}
                description={t("insights.none_match_body")}
                action={
                  <Button variant="outline" size="sm" onClick={() => setSearch(undefined)}>
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                title={t("reports.empty")}
                description={t("reports.empty_body")}
                action={canWrite && newButton("outline")}
              />
            )
          }
          footer={
            list.hasNextPage && (
              <div>
                <Button
                  variant="outline"
                  size="sm"
                  loading={list.isFetchingNextPage}
                  onClick={() => list.fetchNextPage()}
                >
                  {t("flags.load_more")}
                </Button>
              </div>
            )
          }
        />
      )}

      <ReportEditor
        open={!!editing}
        report={editing?.report ?? null}
        envId={env.id}
        projectId={project.id}
        projectTz={project.timezone}
        onClose={() => {
          setEditing(null);
          if (startNew)
            void navigate({ to: ".", search: (s) => ({ ...s, new: undefined }), replace: true });
        }}
        onSaved={(r) => !editing?.report && open(r)}
      />
      <ConfirmDialog
        open={!!deleting}
        title={t("reports.delete_title", { name: deleting?.name ?? "" })}
        body={t("reports.delete_body")}
        action={t("reports.delete")}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && del.mutate({ env_id: env.id, id: deleting.id })}
      />
    </Page>
  );
}
