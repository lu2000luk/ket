// `/insights` (08 §2.5): the project's saved insights in one table — kind chip and search in the URL, row opens
// the builder (SQL insights open in the SQL editor), row menu to duplicate, add to a dashboard or delete — under
// the Insights / Dashboards tabs, with "New insight" for every kind and a SQL query.

import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Ellipsis, LayoutDashboard, SquareArrowOutUpRight, Trash2 } from "lucide-react";
import { useState } from "react";
import { AddToDashboardDialog } from "@/components/dashboards/add-to-dashboard";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { EntityIcon } from "@/components/icons/entity-icon";
import { areaTabs, insightHref, NewInsightMenu } from "@/components/insights/area";
import { ConfirmDialog } from "@/components/insights/dialogs";
import { KindLabel, kindLabel } from "@/components/insights/kinds";
import { Page, PageHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import { useOpMutation } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { formatAgo, formatDateTime, t } from "@/lib/i18n";
import { KINDS } from "@/lib/insights/ast";
import type { SavedInsight } from "@/lib/insights/types";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { useDebounced } from "@/lib/use-debounced";

interface Search {
  kind?: string;
  search?: string;
}

export const Route = createFileRoute("/$org/$project/$env/insights/")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    ...(typeof s.kind === "string" && s.kind ? { kind: s.kind } : {}),
    ...(typeof s.search === "string" && s.search ? { search: s.search } : {}),
  }),
  component: InsightsList,
});

function InsightsList() {
  const { org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();
  const [kind] = useUrlFilter("kind");
  const [search, setSearch] = useUrlFilter("search");
  const [deleting, setDeleting] = useState<SavedInsight | null>(null);
  const [adding, setAdding] = useState<SavedInsight | null>(null);
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const canRead = can(project, "insights:read");
  const canWrite = can(project, "insights:write");
  const needle = useDebounced((search ?? "").trim(), 250);
  const list = useOpPages<{
    insights: SavedInsight[];
    next?: string | null;
    total?: number | null;
  }>(
    "insights.list",
    {
      project_id: project.id,
      limit: 100,
      ...(kind ? { kind } : {}),
      ...(needle ? { q: needle } : {}),
    },
    { enabled: canRead },
  );
  const duplicate = useOpMutation<SavedInsight>("insights.create", {
    onSuccess: (ins) => toast.success(t("insights.duplicated", { name: ins.name })),
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("insights.delete", {
    onSuccess: () => {
      setDeleting(null);
      toast.success(t("insights.deleted"));
    },
    onError: (e) => toast.error(e),
  });

  if (!canRead) return <NoAccess />;
  const rows = list.data?.pages.flatMap((p) => p.insights) ?? [];
  const filtered = !!kind || !!needle;

  const columns: Column<SavedInsight>[] = [
    {
      id: "name",
      header: t("insights.name"),
      title: (i) => i.description ?? i.name,
      cell: (i) => (
        <Link
          to={insightHref(base, i) as "/"}
          className="flex min-w-0 items-center gap-2 outline-none hover:underline focus-visible:underline"
        >
          <EntityIcon icon={i.icon} kind="insight" />
          <span className="flex min-w-0 flex-col">
            <span className="truncate font-medium">{i.name}</span>
            {i.description && (
              <span className="truncate text-meta text-muted-foreground">{i.description}</span>
            )}
          </span>
        </Link>
      ),
    },
    {
      id: "kind",
      header: t("insights.kind_col"),
      className: "w-40",
      cell: (i) => <KindLabel kind={i.query.kind} />,
    },
    {
      id: "view",
      header: t("insights.view_col"),
      defaultHidden: !rows.some((i) => i.view_name),
      cell: (i) =>
        i.view_name ? (
          <span className="font-mono text-mono text-muted-foreground">{i.view_name}</span>
        ) : null,
    },
    {
      id: "updated",
      header: t("insights.updated"),
      className: "w-36",
      cell: (i) => (
        <time
          dateTime={i.updated_at}
          title={formatDateTime(i.updated_at)}
          className="text-muted-foreground tabular-nums"
        >
          {formatAgo(i.updated_at)}
        </time>
      ),
    },
    {
      id: "actions",
      header: <span className="sr-only">{t("insights.actions")}</span>,
      label: t("insights.actions"),
      hideable: false,
      className: "w-12 text-end",
      cell: (i) => (
        <RowMenu
          insight={i}
          canWrite={canWrite}
          onOpen={() => void navigate({ href: insightHref(base, i) })}
          onDuplicate={() =>
            duplicate.mutate({
              project_id: project.id,
              name: t("insights.copy_of", { name: i.name }),
              ...(i.description ? { description: i.description } : {}),
              ...(i.icon ? { icon: i.icon } : {}),
              query: i.query,
            })
          }
          onAdd={() => setAdding(i)}
          onDelete={() => setDeleting(i)}
        />
      ),
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("insights.title")}
        tabs={areaTabs(base)}
        actions={
          canWrite && (
            <NewInsightMenu
              base={base}
              canSql={can(project, "sql:read")}
              canMetric={can(project, "analytics:read")}
              canSpend={can(project, "ad_spend:read")}
            />
          )
        }
      />

      {list.isError ? (
        <QueryError error={list.error} retry={() => list.refetch()} className="" />
      ) : (
        <DataGrid
          id="insights"
          label={t("insights.title")}
          columns={columns}
          rows={list.isPending ? undefined : rows}
          rowKey={(i) => i.id}
          loading={list.isPending}
          paging={list}
          onOpen={(i) => void navigate({ href: insightHref(base, i) })}
          toolbar={
            <FilterBar
              className="flex-1"
              filters={[
                {
                  key: "kind",
                  label: t("insights.filter_kind"),
                  options: [...KINDS, "sql"].map((k) => ({ value: k, label: kindLabel(k) })),
                },
              ]}
            >
              <Input
                type="search"
                size="sm"
                aria-label={t("insights.search")}
                placeholder={t("insights.search_placeholder")}
                className="w-64 max-w-full"
                value={search ?? ""}
                onChange={(e) => setSearch(e.target.value || undefined)}
              />
            </FilterBar>
          }
          empty={
            filtered ? (
              <EmptyState
                variant="no-results"
                title={t("insights.none_match")}
                description={t("insights.none_match_body")}
                action={
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => void navigate({ to: ".", search: {} as never, replace: true })}
                  >
                    {t("filter.clear_all")}
                  </Button>
                }
              />
            ) : (
              <EmptyState
                title={t("insights.empty")}
                description={t("insights.empty_body")}
                action={
                  canWrite && (
                    <NewInsightMenu
                      base={base}
                      canSql={can(project, "sql:read")}
                      canMetric={can(project, "analytics:read")}
                      canSpend={can(project, "ad_spend:read")}
                      variant="outline"
                    />
                  )
                }
              />
            )
          }
        />
      )}

      <ConfirmDialog
        open={!!deleting}
        title={t("insights.delete_title", { name: deleting?.name ?? "" })}
        body={t("insights.delete_body")}
        action={t("insights.delete")}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, id: deleting.id })}
      />
      <AddToDashboardDialog
        insight={adding}
        projectId={project.id}
        onClose={() => setAdding(null)}
      />
    </Page>
  );
}

function RowMenu({
  insight,
  canWrite,
  onOpen,
  onDuplicate,
  onAdd,
  onDelete,
}: {
  insight: SavedInsight;
  canWrite: boolean;
  onOpen: () => void;
  onDuplicate: () => void;
  onAdd: () => void;
  onDelete: () => void;
}) {
  return (
    <Menu>
      <MenuTrigger
        render={
          <Button
            variant="ghost"
            size="icon-sm"
            aria-label={t("insights.actions_for", { name: insight.name })}
          />
        }
      >
        <Ellipsis aria-hidden />
      </MenuTrigger>
      <MenuPopup align="end">
        <MenuItem onClick={onOpen}>
          <SquareArrowOutUpRight aria-hidden />
          {insight.query.kind === "sql" ? t("insights.open_sql") : t("insights.open")}
        </MenuItem>
        {canWrite && (
          <>
            <MenuItem onClick={onAdd}>
              <LayoutDashboard aria-hidden />
              {t("dash.add_to_ellipsis")}
            </MenuItem>
            <MenuItem onClick={onDuplicate}>
              <Copy aria-hidden />
              {t("insights.duplicate")}
            </MenuItem>
            <MenuSeparator />
            <MenuItem variant="destructive" onClick={onDelete}>
              <Trash2 aria-hidden />
              {t("insights.delete")}
            </MenuItem>
          </>
        )}
      </MenuPopup>
    </Menu>
  );
}
