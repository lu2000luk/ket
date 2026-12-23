// `/compliance/legal/parties` (22 §12.2): the customers, partners and vendors documents are made for. A row opens its
// sheet; its menu starts a document for it.
import { createFileRoute } from "@tanstack/react-router";
import { Building2, FilePlus2, Files, Pencil, Plus, Trash2 } from "lucide-react";
import { useState } from "react";
import { MaybeMasked } from "@/components/compliance/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { Find, NoMatch, useLegal, useSearch } from "@/components/legal/parts";
import { PartySheet } from "@/components/legal/party-sheet";
import { legalTabs } from "@/components/legal/tabs";
import { HideWhenEmpty } from "@/components/page";
import { Ago, SettingsPage, useSave } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import type { Party } from "@/lib/legal";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/parties")({
  head: () => ({ meta: [{ title: `${t("lg.tab_parties")} · Ket` }] }),
  component: PartiesPage,
});

function PartiesPage() {
  const { pid, base, canRead, canWrite, canDelete } = useLegal();
  const find = useSearch();
  const [sheet, setSheet] = useState<{ party?: Party } | null>(null);
  // the closing sheet keeps its party while it slides out
  const [last, setLast] = useState(sheet);
  if (sheet && sheet !== last) setLast(sheet);
  const remove = useSave("legal_parties.delete", undefined, t("lgp.deleted"));
  const q = useOpPages<{ parties: Party[]; next: string | null }>(
    "legal_parties.list",
    { project_id: pid, q: find.q, limit: 50 },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.parties);
  const add = canWrite && (
    <Button onClick={() => setSheet({})}>
      <Plus aria-hidden />
      {t("lgp.new")}
    </Button>
  );
  const columns: Column<Party>[] = [
    {
      id: "name",
      header: t("lgp.company"),
      className: "min-w-56",
      cell: (p) => <TwoLine primary={p.legal_name} secondary={p.website ?? p.country} />,
    },
    {
      id: "signatory",
      header: t("lgp.signatory"),
      className: "max-w-64",
      cell: (p) =>
        p.masked ? (
          <MaybeMasked value={null} />
        ) : p.signatory?.name || p.signatory?.email ? (
          <TwoLine
            primary={p.signatory.name ?? p.signatory.email}
            secondary={p.signatory.name ? p.signatory.email : null}
          />
        ) : (
          <span className="text-muted-foreground">—</span>
        ),
    },
    {
      id: "contacts",
      header: t("lgp.contacts"),
      numeric: true,
      cell: (p) => (p.masked ? "—" : p.contacts.length),
    },
    {
      id: "notices",
      header: t("lgp.notices_short"),
      cell: (p) => (p.notices ? t("lg.yes") : t("lg.no")),
    },
    {
      id: "country",
      header: t("lg.co.country"),
      defaultHidden: true,
      cell: (p) => p.country ?? "—",
    },
    { id: "updated", header: t("lg.updated"), cell: (p) => <Ago at={p.updated_at} /> },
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
          id="legal-parties"
          label={t("lg.tab_parties")}
          lines={2}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(p) => p.id}
          onOpen={(p) => setSheet({ party: p })}
          rowActions={(p) => [
            canWrite && {
              id: "document",
              label: t("lgp.new_document"),
              icon: <FilePlus2 aria-hidden />,
              href: `${base}?new=1&party=${p.id}`,
            },
            {
              id: "documents",
              label: t("lgp.documents"),
              icon: <Files aria-hidden />,
              href: `${base}?party=${p.id}`,
            },
            canWrite && {
              id: "edit",
              label: t("lg.edit"),
              icon: <Pencil aria-hidden />,
              onSelect: () => setSheet({ party: p }),
            },
            canDelete && {
              id: "delete",
              label: t("lgp.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("lgp.delete_title", { name: p.legal_name }),
                description: t("lgp.delete_body"),
              },
              onSelect: () => remove.mutateAsync({ project_id: pid, id: p.id }),
            },
          ]}
          toolbar={<Find label={t("lgp.search")} value={find.text} onChange={find.setText} />}
          empty={
            find.q ? (
              <NoMatch onClear={() => find.setText("")} />
            ) : (
              <EmptyState
                firstRun
                icon={<Building2 aria-hidden />}
                title={t("lgp.empty")}
                action={add}
              />
            )
          }
          paging={q}
        />
      )}
      <PartySheet open={!!sheet} party={last?.party} onOpenChange={(o) => !o && setSheet(null)} />
    </SettingsPage>
  );
}
