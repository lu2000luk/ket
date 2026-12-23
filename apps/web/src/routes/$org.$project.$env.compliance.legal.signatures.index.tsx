// `/compliance/legal/signatures` (22 §14, §27): every envelope with how far its signers are.
import { createFileRoute, Link } from "@tanstack/react-router";
import { PenLine } from "lucide-react";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid, TwoLine } from "@/components/data-grid";
import { EnvelopeStatus, linkClass, NoMatch, useLegal } from "@/components/legal/parts";
import { legalTabs } from "@/components/legal/tabs";
import { useEnvelopeActions } from "@/components/legal/use-envelope-actions";
import { Ago, SettingsPage } from "@/components/settings/kit";
import { EmptyState, NoAccess, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { useOpPages } from "@/lib/data";
import { t } from "@/lib/i18n";
import {
  ENVELOPE_STATUSES,
  type Envelope,
  formatDay,
  lgOptions,
  myTurn,
  openEnvelope,
} from "@/lib/legal";

interface Search {
  status?: string;
  document?: string;
}
const text = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/signatures/")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    status: text(s.status),
    document: text(s.document),
  }),
  head: () => ({ meta: [{ title: `${t("lg.tab_signatures")} · Ket` }] }),
  component: SignaturesPage,
});

function SignaturesPage() {
  const { pid, base, params, me, canRead } = useLegal();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  const { actions, dialogs } = useEnvelopeActions();
  const q = useOpPages<{ envelopes: Envelope[]; next: string | null }>(
    "legal_envelopes.list",
    { project_id: pid, status: search.status, document_id: search.document, limit: 50 },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  const columns: Column<Envelope>[] = [
    {
      id: "document",
      header: t("lge.document"),
      className: "min-w-60",
      cell: (e) => (
        <TwoLine
          primary={
            <Link
              to="/$org/$project/$env/compliance/legal/signatures/$envelopeId"
              params={{ ...params, envelopeId: e.id }}
              className={linkClass}
            >
              {e.document_title}
            </Link>
          }
          secondary={<span className="font-mono">{e.document_number}</span>}
        />
      ),
    },
    {
      id: "status",
      header: t("lgd.status"),
      cell: (e) => (
        <span className="flex items-center gap-2">
          <EnvelopeStatus status={e.status} />
          {myTurn(e, me.member.id) && <Badge variant="warning">{t("lge.your_turn")}</Badge>}
        </span>
      ),
    },
    {
      id: "signers",
      header: t("lge.signed_of"),
      numeric: true,
      cell: (e) => {
        const people = e.signers.filter((s) => s.role !== "cc");
        return `${people.filter((s) => s.status === "signed").length} / ${people.length}`;
      },
    },
    {
      id: "waiting",
      header: t("lge.waiting_for"),
      className: "max-w-56",
      cell: (e) =>
        (openEnvelope(e.status) ? e.signers : [])
          .filter((s) => ["notified", "opened", "verified"].includes(s.status))
          .map((s) => s.name ?? t("lge.hidden_name"))
          .join(", ") || <span className="text-muted-foreground">—</span>,
    },
    { id: "sent", header: t("lge.sent_at"), cell: (e) => <Ago at={e.sent_at} /> },
    { id: "expires", header: t("lgd.expires"), cell: (e) => formatDay(e.expires_at?.slice(0, 10)) },
  ];
  const to = (change: Partial<Search>) =>
    void navigate({ search: (s) => ({ ...s, ...change }), replace: true });
  return (
    <SettingsPage title={t("nav.legal")} tabs={legalTabs(base)}>
      {q.isError && !q.data ? (
        <QueryError error={q.error} retry={() => q.refetch()} className="" />
      ) : (
        <DataGrid
          id="legal-envelopes"
          label={t("lg.tab_signatures")}
          lines={2}
          columns={columns}
          rows={q.data?.pages.flatMap((p) => p.envelopes)}
          loading={q.isPending}
          rowKey={(e) => e.id}
          onOpen={(e) =>
            void navigate({
              to: "/$org/$project/$env/compliance/legal/signatures/$envelopeId",
              params: { ...params, envelopeId: e.id },
            })
          }
          rowActions={actions}
          toolbar={
            <Choice
              label={t("lgd.status")}
              value={search.status ?? ""}
              options={[
                { value: "", label: t("lg.any_status") },
                ...lgOptions("est", ENVELOPE_STATUSES),
              ]}
              onChange={(v) => to({ status: v || undefined })}
            />
          }
          empty={
            search.status || search.document ? (
              <NoMatch onClear={() => to({ status: undefined, document: undefined })} />
            ) : (
              <EmptyState
                icon={<PenLine aria-hidden />}
                title={t("lge.empty")}
                action={
                  <Button
                    variant="outline"
                    render={
                      <Link
                        to="/$org/$project/$env/compliance/legal"
                        params={params}
                        search={{ status: "ready", audience: "customer" }}
                      />
                    }
                  >
                    {t("lge.choose_document")}
                  </Button>
                }
              />
            )
          }
          paging={q}
        />
      )}
      {dialogs}
    </SettingsPage>
  );
}
