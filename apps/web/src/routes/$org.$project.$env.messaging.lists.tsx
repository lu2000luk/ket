// Audience lists (22 §4, #421): uploaded files and URL lists that broadcast audiences include or exclude; a row opens
// its detail sheet, "New list" the upload and mapping dialog.

import { createFileRoute } from "@tanstack/react-router";
import { FileUp, Link2, ListChecks, Plus, Trash2 } from "lucide-react";
import { useEffect, useState } from "react";
import { type Column, DataGrid } from "@/components/data-grid";
import { Ago } from "@/components/detail";
import { listTabs } from "@/components/marketing/broadcast-composer";
import { LIST_TONE, ListDialog, ListSheet } from "@/components/marketing/list-upload";
import { label, useScope } from "@/components/marketing/shared";
import { HideWhenEmpty, Page, PageHeader } from "@/components/page";
import { useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { type AudienceList, ratePct } from "@/lib/broadcasts";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/messaging/lists")({
  head: () => ({ meta: [{ title: `${t("bc.lists")} · Ket` }] }),
  component: ListsPage,
});

function ListsPage() {
  const { org, project, env } = useScope();
  const [creating, setCreating] = useState(false);
  const [open, setOpen] = useState<AudienceList | null>(null);
  // an import running: poll until it finishes
  const [poll, setPoll] = useState(false);
  const q = useOpPages<{ audience_lists: AudienceList[]; next: string | null }>(
    "audience_lists.list",
    { env_id: env.id, limit: 100 },
    { refetchInterval: poll ? 5000 : false },
  );
  const importing = !!q.data?.pages.some((p) =>
    p.audience_lists.some((l) => l.status === "importing"),
  );
  useEffect(() => setPoll(importing), [importing]);
  const remove = useSave("audience_lists.delete", undefined, t("bc.list_deleted"));
  if (!can(project, "messaging:read")) return <NoAccess />;
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  const write = can(project, "messaging:write");

  const columns: Column<AudienceList>[] = [
    {
      id: "name",
      header: t("mk.name"),
      cell: (l) => (
        <span className="flex min-w-0 items-center gap-2">
          {l.source === "url" ? (
            <Link2
              aria-label={t("bc.list_source_url")}
              className="size-4 shrink-0 text-muted-foreground"
            />
          ) : (
            <FileUp
              aria-label={t("bc.list_source_upload")}
              className="size-4 shrink-0 text-muted-foreground"
            />
          )}
          <span className="truncate font-medium">{l.name}</span>
        </span>
      ),
    },
    {
      id: "status",
      header: t("mk.status"),
      cell: (l) => <StatusBadge tone={LIST_TONE[l.status]} label={label("liststatus", l.status)} />,
    },
    { id: "size", header: t("bc.list_members"), numeric: true, cell: (l) => formatNumber(l.size) },
    {
      id: "matched",
      header: t("bc.list_match_rate"),
      numeric: true,
      hideable: true,
      cell: (l) => (l.import?.rows ? ratePct((l.import.matched ?? 0) / l.import.rows) : "—"),
    },
    {
      id: "kind",
      header: t("bc.list_id_kind"),
      hideable: true,
      cell: (l) => label("idkind", l.id_kind),
    },
    {
      id: "columns",
      header: t("bc.list_columns"),
      hideable: true,
      defaultHidden: true,
      cell: (l) => (
        <span className="truncate font-mono text-mono">
          {l.columns.map((c) => `list.${c}`).join(", ")}
        </span>
      ),
    },
    {
      id: "imported",
      header: t("bc.list_last_import"),
      cell: (l) => <Ago iso={l.import?.finished_at ?? l.import?.queued_at ?? null} />,
    },
  ];

  return (
    <Page>
      <PageHeader
        title={t("mk.broadcasts")}
        tabs={listTabs(base)}
        actions={
          write && (
            <HideWhenEmpty>
              <Button onClick={() => setCreating(true)}>
                <Plus aria-hidden />
                {t("bc.new_list")}
              </Button>
            </HideWhenEmpty>
          )
        }
      />
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} />
      ) : (
        <DataGrid
          id="bc-lists"
          label={t("bc.lists")}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.audience_lists)}
          rowKey={(l) => l.id}
          loading={q.isPending}
          paging={q}
          onOpen={setOpen}
          rowActions={(l) => [
            write && {
              id: "delete",
              label: t("mk.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("bc.list_delete_title", { name: l.name }),
                description: t("bc.list_delete_body"),
              },
              onSelect: () => remove.mutateAsync({ env_id: env.id, id: l.id }),
            },
          ]}
          empty={
            <EmptyState
              firstRun
              icon={<ListChecks aria-hidden />}
              title={t("bc.no_lists_yet")}
              action={
                write && (
                  <Button onClick={() => setCreating(true)}>
                    <Plus aria-hidden />
                    {t("bc.new_list")}
                  </Button>
                )
              }
            />
          }
        />
      )}
      {creating && <ListDialog onClose={() => setCreating(false)} onDone={setOpen} />}
      {open && <ListSheet key={open.id} list={open} onClose={() => setOpen(null)} />}
    </Page>
  );
}
