// `/compliance/legal/signatures/new?document=…` (22 §14.1): sending a document for signature. A document that already
// has a draft envelope goes on with that one.
import { createFileRoute, Navigate } from "@tanstack/react-router";
import { EnvelopeEditor } from "@/components/legal/envelope-editor";
import { useLegal, useLegalSettings } from "@/components/legal/parts";
import { Page, PageHeader } from "@/components/page";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { DocumentDetail, Party } from "@/lib/legal";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/signatures/new")({
  validateSearch: (s: Record<string, unknown>): { document?: string } =>
    typeof s.document === "string" && s.document ? { document: s.document } : {},
  head: () => ({ meta: [{ title: `${t("lge.new")} · Ket` }] }),
  component: NewEnvelopePage,
});

function NewEnvelopePage() {
  const { pid, base, params, canAdmin } = useLegal();
  const { document: id } = Route.useSearch();
  const doc = useOpQuery<DocumentDetail>(
    "legal_documents.get",
    { project_id: pid, id: id ?? "" },
    { enabled: canAdmin && !!id },
  );
  const settings = useLegalSettings();
  const partyId = doc.data?.document.party_id;
  const party = useOpQuery<Party>(
    "legal_parties.get",
    { project_id: pid, id: partyId ?? "" },
    { enabled: !!partyId, retry: false },
  );
  if (!canAdmin) return <NoAccess />;
  if (!id)
    return (
      <Navigate
        to="/$org/$project/$env/compliance/legal"
        params={params}
        search={{ status: "ready", audience: "customer" }}
        replace
      />
    );
  const failed = [doc, settings].find((q) => q.isError && !q.data);
  if (failed) return <QueryError error={failed.error} retry={() => failed.refetch()} />;
  if (!doc.data || !settings.data || (partyId && party.isPending)) return <PageSkeleton />;
  const { document: d, envelope } = doc.data;
  if (envelope && ["draft", "sent", "in_progress"].includes(envelope.status))
    return (
      <Navigate
        to="/$org/$project/$env/compliance/legal/signatures/$envelopeId"
        params={{ ...params, envelopeId: envelope.id }}
        replace
      />
    );
  return (
    <Page className="gap-5">
      <PageHeader
        title={t("lge.new")}
        breadcrumb={[
          { label: t("nav.legal"), href: base },
          { label: d.number, href: `${base}/documents/${d.id}` },
          { label: t("lge.new") },
        ]}
        meta={
          <>
            <span>{d.title}</span>
            <span className="font-mono">{d.number}</span>
            {d.party_name && <span>{d.party_name}</span>}
          </>
        }
      />
      <EnvelopeEditor
        key={d.id}
        detail={doc.data}
        party={party.data ?? null}
        settings={settings.data}
        envelope={null}
      />
    </Page>
  );
}
