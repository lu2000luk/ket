// `/compliance/legal/pages` (22 §16): the public pages where customers ask for an agreement and sign it, with what
// each has waiting.
import { createFileRoute, Link } from "@tanstack/react-router";
import { PanelTop, Pencil, Plus } from "lucide-react";
import { useState } from "react";
import { NameDialog } from "@/components/compliance/dsr-form/dialogs";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { Find, linkClass, NoMatch, useLegal, useSearch } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { usePageActions } from "@/components/legal/use-page-actions";
import { HideWhenEmpty } from "@/components/page";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import { PAGE_TONE, type PageRow } from "@/lib/legal-page";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/pages/")({
  head: () => ({ meta: [{ title: `${t("lg.tab_pages")} · Ket` }] }),
  component: PagesPage,
});

const total = (counts: Record<string, number>) => Object.values(counts).reduce((a, b) => a + b, 0);

function PagesPage() {
  const { pid, env, base, params, canRead, canAdmin } = useLegal();
  const navigate = Route.useNavigate();
  const find = useSearch();
  const [creating, setCreating] = useState(false);
  const { actions, dialogs } = usePageActions();
  const open = (id: string) =>
    void navigate({
      to: "/$org/$project/$env/compliance/legal/pages/$pageId",
      params: { ...params, pageId: id },
      search: {},
    });
  const create = useSave<{ id: string }>(
    "legal_request_pages.create",
    (p) => open(p.id),
    t("lgb.created"),
  );
  const q = useOpPages<{ pages: PageRow[]; next: string | null }>(
    "legal_request_pages.list",
    { project_id: pid, q: find.q, limit: 50 },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  const add = canAdmin && (
    <Button onClick={() => setCreating(true)}>
      <Plus aria-hidden />
      {t("lgb.new")}
    </Button>
  );
  const columns: Column<PageRow>[] = [
    {
      id: "name",
      header: t("dsrf.name"),
      className: "min-w-56",
      cell: (p) => (
        <TwoLine
          primary={
            <Link
              to="/$org/$project/$env/compliance/legal/pages/$pageId"
              params={{ ...params, pageId: p.id }}
              search={{}}
              className={linkClass}
            >
              {p.name}
            </Link>
          }
          secondary={<span className="font-mono">/{p.slug}</span>}
        />
      ),
    },
    {
      id: "status",
      header: t("lgd.status"),
      cell: (p) => (
        <span className="flex items-center gap-2">
          <StatusBadge status={p.status} tone={PAGE_TONE[p.status]} />
          {p.changed && p.status !== "draft" && (
            <Badge variant="outline">{t("dsrf.unpublished")}</Badge>
          )}
        </span>
      ),
    },
    {
      id: "waiting",
      header: t("lg.rst.needs_review"),
      numeric: true,
      cell: (p) => p.requests.needs_review ?? 0,
    },
    {
      id: "signed",
      header: t("lg.rst.signed"),
      numeric: true,
      cell: (p) => p.requests.signed ?? 0,
    },
    {
      id: "requests",
      header: t("lg.tab_requests"),
      numeric: true,
      cell: (p) => (
        <Link
          to="/$org/$project/$env/compliance/legal/requests"
          params={params}
          search={{ page: p.id, status: "all" }}
          className={linkClass}
        >
          {total(p.requests)}
        </Link>
      ),
    },
    { id: "published", header: t("lgt.published_at"), cell: (p) => <Ago at={p.published_at} /> },
  ];
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={<HideWhenEmpty>{add}</HideWhenEmpty>}
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-pages"
          label={t("lg.tab_pages")}
          lines={2}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.pages)}
          loading={q.isPending}
          rowKey={(p) => p.id}
          onOpen={(p) => open(p.id)}
          rowActions={(p) => [
            {
              id: "edit",
              label: t("lg.edit"),
              icon: <Pencil aria-hidden />,
              onSelect: () => open(p.id),
            },
            ...actions(p, { publish: true }),
          ]}
          toolbar={<Find label={t("lgb.search")} value={find.text} onChange={find.setText} />}
          empty={
            find.q ? (
              <NoMatch onClear={() => find.setText("")} />
            ) : (
              <EmptyState
                firstRun
                icon={<PanelTop aria-hidden />}
                title={t("lgb.empty")}
                action={add}
              />
            )
          }
          paging={q}
        />
      )}
      <NameDialog
        title={t("lgb.new")}
        action={t("lgb.create")}
        open={creating}
        onOpenChange={setCreating}
        examples={[t("lgb.name_example"), "dpa"]}
        pending={create.isPending}
        onSubmit={(v) => create.mutate({ project_id: pid, env_id: env.id, ...v })}
      />
      {dialogs}
    </SettingsPage>
  );
}
