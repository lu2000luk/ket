// `/cohorts` (08 §2.5, 02 §10.6): the project's cohorts (cohorts.list) on the house DataGrid with this env's size
// and last refresh; search (`?q=`, client side over the loaded pages) and a kind chip (`?kind=`). "New cohort"
// opens the rules builder above the list; "Import CSV" makes a static cohort (cohorts.import_csv); rows duplicate
// and delete.
import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { Copy, Plus, Trash2, Upload, X } from "lucide-react";
import { useState } from "react";
import { CsvImportDialog } from "@/components/data/csv-import";
import { Confirm, LoadMore } from "@/components/data/parts";
import { completeRules, RulesEditor } from "@/components/data/rules-editor";
import { SaveCohortDialog } from "@/components/data/save-cohort";
import { type Column, DataGrid } from "@/components/data-grid";
import { FilterBar, useUrlFilter } from "@/components/filter-bar";
import { HideWhenEmpty, Page, PageHeader, Panel, SectionHeader } from "@/components/page";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Ago } from "@/components/time";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useOpMutation } from "@/lib/api";
import { type Cohort, type Rule, useOpPages } from "@/lib/data";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/cohorts/")({ component: Cohorts });

function Cohorts() {
  const { org, project, env } = Route.useRouteContext();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const navigate = useNavigate();
  const write = can(project, "cohorts:write");
  const [q0, setQ] = useUrlFilter("q");
  const [search, setSearch] = useState(q0 ?? "");
  const [kind] = useUrlFilter("kind");
  const [creating, setCreating] = useState(false);
  const [rules, setRules] = useState<Rule[]>([]);
  const [saving, setSaving] = useState(false);
  const [importing, setImporting] = useState(false);
  const [deleting, setDeleting] = useState<Cohort | null>(null);
  const q = useOpPages<{ cohorts: Cohort[]; next?: string | null }>(
    "cohorts.list",
    { project_id: project.id, limit: 100 },
    { enabled: can(project, "cohorts:read") },
  );
  const duplicate = useOpMutation<Cohort>("cohorts.duplicate", {
    onSuccess: (c) => {
      toast.success(t("cohorts.created", { name: c.name }));
      void navigate({ href: `${base}/cohorts/${encodeURIComponent(c.id)}` });
    },
    onError: (e) => toast.error(e),
  });
  const del = useOpMutation("cohorts.delete", {
    onSuccess: () => {
      toast.success(t("cohorts.deleted"));
      setDeleting(null);
    },
    onError: (e) => toast.error(e),
  });
  if (!can(project, "cohorts:read")) return <NoAccess />;
  const all = q.data?.pages.flatMap((p) => p.cohorts);
  const needle = search.trim().toLowerCase();
  const cohorts = all?.filter(
    (c) =>
      (!kind || c.kind === kind) &&
      (!needle ||
        c.name.toLowerCase().includes(needle) ||
        (c.description ?? "").toLowerCase().includes(needle)),
  );
  const filled = completeRules(rules);
  const mat = (c: Cohort) => c.materializations?.find((m) => m.env_id === env.id);
  const href = (c: Cohort) => `${base}/cohorts/${encodeURIComponent(c.id)}`;

  const columns: Column<Cohort>[] = [
    {
      id: "name",
      header: t("cohorts.name"),
      title: (c) => c.name,
      cell: (c) => (
        <span className="flex min-w-0 items-center gap-2">
          <Link
            to={href(c) as "/"}
            className="truncate rounded-sm hover:underline focus-visible:outline-2 focus-visible:outline-ring"
          >
            {c.name}
          </Link>
          {mat(c)?.last_error && <StatusBadge tone="error" label={t("cohorts.refresh_failed")} />}
        </span>
      ),
    },
    {
      id: "kind",
      header: t("cohorts.kind"),
      cell: (c) => (
        <StatusBadge
          tone={c.kind === "dynamic" ? "info" : "neutral"}
          label={t(`cohorts.kind_${c.kind}` as MessageKey)}
        />
      ),
    },
    {
      id: "size",
      header: t("cohorts.size"),
      numeric: true,
      cell: (c) => {
        const n = mat(c)?.size;
        return n == null ? <span className="text-muted-foreground">—</span> : formatNumber(n);
      },
    },
    {
      id: "description",
      header: t("cohorts.description"),
      title: (c) => c.description ?? undefined,
      cell: (c) => c.description || <span className="text-muted-foreground">—</span>,
    },
    {
      id: "refreshed",
      header: t("cohort.refreshed"),
      cell: (c) => <Ago iso={mat(c)?.materialized_at} />,
    },
    {
      id: "updated",
      header: t("cohorts.updated"),
      defaultHidden: true,
      cell: (c) => <Ago iso={c.updated_at} />,
    },
    ...(write
      ? [
          {
            id: "actions",
            header: <span className="sr-only">{t("data.actions")}</span>,
            label: t("data.actions"),
            hideable: false,
            className: "w-px text-end",
            cell: (c: Cohort) => (
              <span className="flex justify-end gap-0.5">
                <Button
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("cohorts.duplicate_label", { name: c.name })}
                  title={t("cohorts.duplicate_label", { name: c.name })}
                  onClick={() => duplicate.mutate({ project_id: project.id, id: c.id })}
                >
                  <Copy aria-hidden />
                </Button>
                <Button
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("cohorts.delete_label", { name: c.name })}
                  title={t("cohorts.delete_label", { name: c.name })}
                  onClick={() => setDeleting(c)}
                >
                  <Trash2 aria-hidden />
                </Button>
              </span>
            ),
          },
        ]
      : []),
  ];

  return (
    <Page>
      <PageHeader
        title={t("cohorts.title")}
        actions={
          write && (
            <>
              <Button variant="outline" onClick={() => setImporting(true)}>
                <Upload aria-hidden />
                {t("cohorts.import_csv")}
              </Button>
              <HideWhenEmpty>
                <Button onClick={() => setCreating(!creating)} aria-expanded={creating}>
                  <Plus aria-hidden />
                  {t("cohorts.new")}
                </Button>
              </HideWhenEmpty>
            </>
          )
        }
      />
      {creating && (
        <Panel className="flex flex-col gap-4 p-4">
          <SectionHeader
            title={t("cohorts.new")}
            actions={
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("common.cancel")}
                onClick={() => setCreating(false)}
              >
                <X aria-hidden />
              </Button>
            }
          />
          <RulesEditor
            label={t("cohorts.rules")}
            rules={rules}
            onChange={setRules}
            scopes={["user", "behavior", "cohort"]}
            cohorts={(all ?? []).map((c) => ({ value: c.id, label: c.name }))}
          />
          <div>
            <Button
              size="sm"
              disabled={filled.length === 0}
              title={filled.length === 0 ? t("cohorts.create_needs_rule") : undefined}
              onClick={() => setSaving(true)}
            >
              {t("cohorts.create")}
            </Button>
          </div>
        </Panel>
      )}
      {q.isError ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="cohorts"
          label={t("cohorts.title")}
          columns={columns}
          rows={cohorts}
          rowKey={(c) => c.id}
          loading={q.isPending}
          onOpen={(c) => void navigate({ href: href(c) })}
          toolbar={
            <FilterBar
              filters={[
                {
                  key: "kind",
                  label: t("cohorts.kind"),
                  options: [
                    { value: "dynamic", label: t("cohorts.kind_dynamic") },
                    { value: "static", label: t("cohorts.kind_static") },
                  ],
                },
              ]}
            >
              <Input
                type="search"
                size="sm"
                aria-label={t("cohorts.search")}
                placeholder={t("cohorts.search")}
                className="order-first max-w-xs"
                value={search}
                onChange={(e) => {
                  setSearch(e.target.value);
                  setQ(e.target.value.trim() || undefined);
                }}
              />
            </FilterBar>
          }
          empty={
            needle || kind ? (
              <EmptyState
                variant="no-results"
                title={t("cohorts.no_match")}
                description={t("cohorts.no_match_body")}
              />
            ) : (
              <EmptyState
                firstRun
                title={t("cohorts.empty")}
                description={t("cohorts.empty_body")}
                action={
                  write && (
                    <Button size="sm" variant="outline" onClick={() => setCreating(true)}>
                      <Plus aria-hidden />
                      {t("cohorts.new")}
                    </Button>
                  )
                }
              />
            )
          }
          footer={<LoadMore q={q} />}
        />
      )}
      <SaveCohortDialog
        open={saving}
        onOpenChange={setSaving}
        source={{ kind: "rules", rules: filled }}
        projectId={project.id}
        envId={env.id}
        base={base}
      />
      <CsvImportDialog
        open={importing}
        onOpenChange={setImporting}
        projectId={project.id}
        base={base}
      />
      <Confirm
        open={!!deleting}
        onOpenChange={(o) => !o && setDeleting(null)}
        title={t("cohorts.delete_title", { name: deleting?.name ?? "" })}
        description={t("cohorts.delete_body")}
        action={t("cohorts.delete")}
        loading={del.isPending}
        onConfirm={() => deleting && del.mutate({ project_id: project.id, id: deleting.id })}
      />
    </Page>
  );
}
