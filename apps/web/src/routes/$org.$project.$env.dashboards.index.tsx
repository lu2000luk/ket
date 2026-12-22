// `/dashboards` (08 §2.5, 02 §10.9): the project's dashboards in one table (name, tiles, updated), search in the
// URL, row opens the grid; "New dashboard" names one and opens it, "From template" makes one of a shipped template
// (21 §7), "Import Grafana dashboard" one of a Grafana JSON (26 §19); the row menu renames, duplicates, exports or
// deletes.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, FileJson, LayoutTemplate, Pencil, Plus, Trash2, Upload } from "lucide-react";
import { useState } from "react";
import { GrafanaExportDialog } from "@/components/dashboards/grafana-export";
import { GrafanaImportDialog } from "@/components/dashboards/grafana-import";
import { TemplateDialog } from "@/components/dashboards/template-dialog";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { EntityIcon } from "@/components/icons/entity-icon";
import { areaTabs } from "@/components/insights/area";
import { ConfirmDialog, SaveDialog } from "@/components/insights/dialogs";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import type { MenuAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpMutation } from "@/lib/api";
import type { Dashboard } from "@/lib/dashboards";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

export const Route = createFileRoute("/$org/$project/$env/dashboards/")({
  validateSearch: (s: Record<string, unknown>): { search?: string } =>
    typeof s.search === "string" && s.search ? { search: s.search } : {},
  component: DashboardsList,
});

function DashboardsList() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [search, setSearch] = useUrlFilter("search");
  const [dialog, setDialog] = useState<{ kind: "new" | "rename"; d?: Dashboard } | null>(null);
  const [deleting, setDeleting] = useState<Dashboard | null>(null);
  const [templating, setTemplating] = useState(false);
  const [importing, setImporting] = useState(false);
  const [exporting, setExporting] = useState<Dashboard | null>(null);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canRead = can(project, "insights:read");
  const canWrite = can(project, "insights:write");
  const needle = useDebounced((search ?? "").trim(), 250);
  const list = useOpPages<{ dashboards: Dashboard[]; next: string | null; total?: number | null }>(
    "dashboards.list",
    { project_id: project.id, limit: 100, ...(needle ? { q: needle } : {}) },
    { enabled: canRead },
  );
  const create = useOpMutation<Dashboard>("dashboards.create");
  const update = useOpMutation<Dashboard>("dashboards.update", {
    onSuccess: () => toast.success(t("dash.saved")),
  });
  const del = useOpMutation("dashboards.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("dash.deleted"));
    },
    onError: (e) => toast.error(e),
  });

  if (!canRead) return <NoAccess />;
  const open = (d: Dashboard) => void navigate({ href: `${base}/dashboards/${d.id}` });
  const rows = list.data?.pages.flatMap((p) => p.dashboards) ?? [];

  const columns: Column<Dashboard>[] = [
    {
      id: "name",
      header: t("dash.name"),
      title: (d) => d.description ?? d.name,
      cell: (d) => (
        <Link
          to={`${base}/dashboards/${d.id}` as "/"}
          className="flex min-w-0 items-center gap-2 outline-none hover:underline focus-visible:underline"
        >
          <EntityIcon icon={d.icon} kind="dashboard" />
          <span className="flex min-w-0 flex-col">
            <span className="truncate font-medium">{d.name}</span>
            {d.description && (
              <span className="truncate text-meta text-muted-foreground">{d.description}</span>
            )}
          </span>
        </Link>
      ),
    },
    {
      id: "tiles",
      header: t("dash.tiles"),
      numeric: true,
      className: "w-24",
      cell: (d) => formatNumber(d.tiles.length),
    },
    {
      id: "updated",
      header: t("insights.updated"),
      className: "w-36",
      cell: (d) => (
        <time
          dateTime={d.updated_at}
          title={formatDateTime(d.updated_at)}
          className="text-muted-foreground tabular-nums"
        >
          {formatAgo(d.updated_at)}
        </time>
      ),
    },
  ];

  const newButton = (variant: "default" | "outline") => (
    <Button variant={variant} onClick={() => setDialog({ kind: "new" })}>
      <Plus aria-hidden />
      {t("dash.new")}
    </Button>
  );
  const templateButton = (
    <Button variant="outline" onClick={() => setTemplating(true)}>
      <LayoutTemplate aria-hidden />
      {t("tpl.from_template")}
    </Button>
  );

  const importButton = (
    <Button variant="outline" onClick={() => setImporting(true)}>
      <Upload aria-hidden />
      {t("gjson.import_title")}
    </Button>
  );
  const exportAction = (d: Dashboard): MenuAction => ({
    id: "export-grafana",
    label: t("gjson.export"),
    icon: <FileJson aria-hidden />,
    onSelect: () => setExporting(d),
  });

  return (
    <Page>
      <PageHeader
        title={t("nav.dashboards")}
        tabs={areaTabs(base)}
        actions={
          canWrite && (
            <HideWhenEmpty>
              {importButton}
              {templateButton}
              {newButton("default")}
            </HideWhenEmpty>
          )
        }
      />
      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="dashboards"
          label={t("nav.dashboards")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(d) => d.id}
          rowActions={
            canWrite
              ? (d) => [
                  {
                    id: "rename",
                    label: t("dash.rename"),
                    icon: <Pencil aria-hidden />,
                    onSelect: () => setDialog({ kind: "rename", d }),
                  },
                  {
                    id: "duplicate",
                    label: t("insights.duplicate"),
                    icon: <Copy aria-hidden />,
                    onSelect: () =>
                      create.mutate(
                        {
                          project_id: project.id,
                          name: t("insights.copy_of", { name: d.name }),
                          ...(d.description ? { description: d.description } : {}),
                          ...(d.icon ? { icon: d.icon } : {}),
                          tiles: d.tiles,
                          variables: d.variables,
                        },
                        {
                          onSuccess: (c) =>
                            toast.success(t("insights.duplicated", { name: c.name })),
                          onError: (e) => toast.error(e),
                        },
                      ),
                  },
                  exportAction(d),
                  {
                    id: "delete",
                    label: t("dash.delete"),
                    icon: <Trash2 aria-hidden />,
                    destructive: true,
                    confirm: "dialog",
                    onSelect: () => setDeleting(d),
                  },
                ]
              : (d) => [exportAction(d)]
          }
          rowActionsLabel={(d) => t("insights.actions_for", { name: d.name })}
          loading={list.isPending}
          onOpen={open}
          toolbar={
            <FilterBar className="flex-1" filters={[]}>
              <Input
                type="search"
                size="sm"
                aria-label={t("insights.search")}
                placeholder={t("dash.search_placeholder")}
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
                title={t("dash.none_match")}
                description={t("insights.none_match_body")}
                action={
                  <Button variant="outline" size="sm" onClick={() => setSearch(undefined)}>
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                firstRun
                title={t("dash.empty")}
                description={t("dash.empty_body")}
                action={
                  canWrite && (
                    <div className="flex flex-wrap justify-center gap-2">
                      {newButton("outline")}
                      {templateButton}
                      {importButton}
                    </div>
                  )
                }
              />
            )
          }
          paging={list}
        />
      )}

      <SaveDialog
        open={!!dialog}
        title={dialog?.kind === "rename" ? t("dash.rename") : t("dash.new")}
        name={dialog?.d?.name ?? ""}
        description={dialog?.d?.description ?? ""}
        onClose={() => setDialog(null)}
        onSave={async ({ name, description }) => {
          if (dialog?.kind === "rename" && dialog.d) {
            await update.mutateAsync({
              project_id: project.id,
              id: dialog.d.id,
              name,
              description,
            });
            setDialog(null);
            return;
          }
          const d = await create.mutateAsync({
            project_id: project.id,
            name,
            ...(description ? { description } : {}),
          });
          setDialog(null);
          open(d);
        }}
      />
      <TemplateDialog
        open={templating}
        projectId={project.id}
        onClose={() => setTemplating(false)}
        onCreated={(d) => {
          setTemplating(false);
          open(d);
        }}
      />
      <GrafanaImportDialog
        open={importing}
        projectId={project.id}
        envId={env.id}
        onClose={() => setImporting(false)}
        onImported={(d) => {
          setImporting(false);
          open(d);
        }}
      />
      <GrafanaExportDialog
        dashboard={exporting}
        envId={env.id}
        onClose={() => setExporting(null)}
      />
      <ConfirmDialog
        open={!!deleting}
        title={t("dash.delete_title", { name: deleting?.name ?? "" })}
        body={t("dash.delete_body")}
        action={t("dash.delete")}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, id: deleting.id })}
      />
    </Page>
  );
}
