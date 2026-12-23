// `/compliance/legal` (22 §11, §27): the project's legal documents, newest first. A new one is made from a template or
// an uploaded PDF in a sheet over the list. Mails to members name an envelope or a request here: both go on to it.
import { createFileRoute, Link, redirect } from "@tanstack/react-router";
import { ChevronDown, FileUp, Plus, Scale } from "lucide-react";
import { useState } from "react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { type NewDocument, NewDocumentSheet } from "@/components/legal/new-document";
import { DocStatus, Find, linkClass, NoMatch, useLegal, useSearch } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { useDocumentActions } from "@/components/legal/use-document-actions";
import { HideWhenEmpty } from "@/components/page";
import { Ago, SettingsPage } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Menu, MenuItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  AUDIENCES,
  DOC_STATUSES,
  DOC_TYPES,
  formatDay,
  type LegalDocument,
  lg,
  lgOptions,
} from "@/lib/legal";

interface Search {
  status?: string;
  type?: string;
  audience?: string;
  party?: string;
  /** "new" opens the sheet of a new document, for `party` or from `template` */
  new?: string;
  template?: string;
}
const text = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/")({
  validateSearch: (
    s: Record<string, unknown>,
  ): Search & { envelope?: string; request?: string } => ({
    status: text(s.status),
    type: text(s.type),
    audience: text(s.audience),
    party: text(s.party),
    new: text(s.new),
    template: text(s.template),
    envelope: text(s.envelope),
    request: text(s.request),
  }),
  beforeLoad: ({ search, params }) => {
    if (search.envelope)
      throw redirect({
        to: "/$org/$project/$env/compliance/legal/signatures/$envelopeId",
        params: { ...params, envelopeId: search.envelope },
        replace: true,
      });
    if (search.request)
      throw redirect({
        to: "/$org/$project/$env/compliance/legal/requests",
        params,
        search: { request: search.request },
        replace: true,
      });
  },
  head: () => ({ meta: [{ title: `${t("nav.legal")} · Ket` }] }),
  component: DocumentsPage,
});

function DocumentsPage() {
  const { pid, base, params, canRead, canWrite } = useLegal();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const find = useSearch();
  const [creating, setCreating] = useState<NewDocument | null>(() =>
    search.new && canWrite
      ? { from: "template", template: search.template, party: search.party }
      : null,
  );
  const { actions, dialogs } = useDocumentActions();
  const to = (change: Partial<Search>) =>
    void navigate({ search: (s) => ({ ...s, ...change }), replace: true });
  const q = useOpPages<{ documents: LegalDocument[]; next: string | null }>(
    "legal_documents.list",
    {
      project_id: pid,
      q: find.q,
      status: search.status,
      type: search.type,
      audience: search.audience,
      party_id: search.new ? undefined : search.party,
      limit: 50,
    },
    { enabled: canRead },
  );
  const open = (id: string) =>
    void navigate({
      to: "/$org/$project/$env/compliance/legal/documents/$documentId",
      params: { ...params, documentId: id },
    });
  if (!canRead) return <NoAccess />;
  const rows = q.data?.pages.flatMap((p) => p.documents);
  const filtered = !!(find.q || search.status || search.type || search.audience || search.party);
  const newButtons = canWrite && (
    <div className="flex">
      <Button className="rounded-e-none" onClick={() => setCreating({ from: "template" })}>
        <Plus aria-hidden />
        {t("lgd.new")}
      </Button>
      <Menu>
        <MenuTrigger
          render={
            <Button
              size="icon"
              className="-ms-px rounded-s-none border-s-primary-foreground/20"
              aria-label={t("lgd.other_ways")}
            />
          }
        >
          <ChevronDown aria-hidden />
        </MenuTrigger>
        <MenuPopup align="end">
          <MenuItem onClick={() => setCreating({ from: "pdf" })}>
            <FileUp aria-hidden />
            {t("lgd.upload")}
          </MenuItem>
        </MenuPopup>
      </Menu>
    </div>
  );
  const columns: Column<LegalDocument>[] = [
    {
      id: "title",
      header: t("lgd.title"),
      className: "min-w-48 xl:min-w-64",
      cell: (d) => (
        <TwoLine
          primary={
            <Link
              to="/$org/$project/$env/compliance/legal/documents/$documentId"
              params={{ ...params, documentId: d.id }}
              className={linkClass}
            >
              {d.title}
            </Link>
          }
          secondary={<span className="font-mono">{d.number}</span>}
        />
      ),
    },
    {
      id: "status",
      header: t("lgd.status"),
      cell: (d) => (
        <span className="flex items-center gap-2">
          <DocStatus status={d.status} />
          {d.facts_changed && <Badge variant="warning">{t("lgd.facts_changed")}</Badge>}
        </span>
      ),
    },
    {
      id: "party",
      header: t("lg.party"),
      className: "max-w-48 xl:max-w-56",
      title: (d) => d.party_name ?? undefined,
      cell: (d) =>
        d.party_name ?? <span className="text-muted-foreground">{lg("aud", d.audience)}</span>,
    },
    {
      id: "type",
      header: t("lgd.type"),
      className: "hidden xl:table-cell",
      cell: (d) => lg("type", d.type),
    },
    {
      id: "version",
      header: t("lg.version"),
      numeric: true,
      className: "hidden xl:table-cell",
      cell: (d) => d.current_version || "—",
    },
    {
      id: "expires",
      header: t("lgd.expires"),
      defaultHidden: true,
      cell: (d) => formatDay(d.expires_at),
    },
    { id: "updated", header: t("lg.updated"), cell: (d) => <Ago at={d.updated_at} /> },
  ];
  return (
    <SettingsPage
      title={t("nav.legal")}
      tabs={legalTabs(base)}
      actions={<HideWhenEmpty>{newButtons}</HideWhenEmpty>}
    >
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-documents"
          label={t("lg.tab_documents")}
          lines={2}
          columns={columns}
          rows={rows}
          loading={q.isPending}
          rowKey={(d) => d.id}
          onOpen={(d) => open(d.id)}
          rowActions={actions}
          toolbar={
            <>
              <Find label={t("lgd.search")} value={find.text} onChange={find.setText} />
              <Choice
                label={t("lgd.status")}
                value={search.status ?? ""}
                options={[
                  { value: "", label: t("lg.any_status") },
                  ...lgOptions("st", DOC_STATUSES),
                ]}
                onChange={(v) => to({ status: v || undefined })}
              />
              <Choice
                label={t("lgd.type")}
                value={search.type ?? ""}
                options={[{ value: "", label: t("lg.any_type") }, ...lgOptions("type", DOC_TYPES)]}
                onChange={(v) => to({ type: v || undefined })}
              />
              <Choice
                label={t("lg.audience")}
                value={search.audience ?? ""}
                options={[
                  { value: "", label: t("lg.any_audience") },
                  ...lgOptions("aud", AUDIENCES),
                ]}
                onChange={(v) => to({ audience: v || undefined })}
              />
            </>
          }
          empty={
            filtered ? (
              <NoMatch
                onClear={() => {
                  find.setText("");
                  to({ status: undefined, type: undefined, audience: undefined, party: undefined });
                }}
              />
            ) : (
              <EmptyState
                firstRun
                icon={<Scale aria-hidden />}
                title={t("lgd.empty")}
                action={newButtons}
              />
            )
          }
          paging={q}
        />
      )}
      <NewDocumentSheet
        value={creating}
        onClose={() => {
          setCreating(null);
          if (search.new) to({ new: undefined, template: undefined, party: undefined });
        }}
        onCreated={(d) => open(d.id)}
      />
      {dialogs}
    </SettingsPage>
  );
}
