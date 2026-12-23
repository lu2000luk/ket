// `/compliance/legal/signatures/$envelopeId` (22 §14, §27): one envelope. Before it is sent its signers and fields are
// edited here; after that the page shows how far everybody is and the trail, which can be verified.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Bell, Copy, Download, PenLine } from "lucide-react";
import { AsideSection, DetailLayout, Facts, Mono } from "@/components/detail";
import { EnvelopeEditor } from "@/components/legal/envelope-editor";
import {
  EnvelopeStatus,
  linkClass,
  useFile,
  useLegal,
  useLegalSettings,
  useProviders,
} from "@/components/legal/parts";
import { Trail } from "@/components/legal/trail";
import { useEnvelopeActions } from "@/components/legal/use-envelope-actions";
import { Page, PageHeader, Panel } from "@/components/page";
import { Ago, when } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { type ActionList, ActionMenu, ContextMenu } from "@/components/ui/action-menu";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { languageName } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import {
  type DocumentDetail,
  type Envelope,
  formatDay,
  lg,
  myTurn,
  openEnvelope,
  SIGNER_TONE,
  type Signer,
} from "@/lib/legal";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/signatures/$envelopeId")(
  {
    head: () => ({ meta: [{ title: `${t("lg.tab_signatures")} · Ket` }] }),
    component: EnvelopePage,
  },
);

function EnvelopePage() {
  const { pid, canRead, canAdmin } = useLegal();
  const { envelopeId } = Route.useParams();
  const q = useOpQuery<Envelope>(
    "legal_envelopes.get",
    { project_id: pid, id: envelopeId },
    {
      enabled: canRead,
      // somebody may be signing right now
      refetchInterval: (x) => (x.state.data && openEnvelope(x.state.data.status) ? 20_000 : false),
    },
  );
  if (!canRead) return <NoAccess />;
  if (q.isPending) return <PageSkeleton />;
  if (!q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return q.data.status === "draft" && canAdmin ? <Draft e={q.data} /> : <Sent e={q.data} />;
}

function Head({ e }: { e: Envelope }) {
  const { base, me, canAdmin } = useLegal();
  const file = useFile("legal_envelopes.download");
  const { pid } = useLegal();
  const { actions, dialogs, sign } = useEnvelopeActions();
  const turn = canAdmin && myTurn(e, me.member.id);
  const primary = turn ? "sign" : e.status === "completed" ? "download" : null;
  return (
    <>
      <PageHeader
        title={e.document_title}
        breadcrumb={[
          { label: t("nav.legal"), href: base },
          { label: t("lg.tab_signatures"), href: `${base}/signatures` },
          { label: e.document_number },
        ]}
        meta={
          <>
            <EnvelopeStatus status={e.status} />
            <span className="font-mono">{e.document_number}</span>
            {openEnvelope(e.status) && e.expires_at && (
              <span title={when(e.expires_at)}>
                {t("lge.open_until", { day: formatDay(e.expires_at.slice(0, 10)) })}
              </span>
            )}
          </>
        }
        actions={
          primary === "sign" ? (
            <Button onClick={() => sign(e)}>
              <PenLine aria-hidden />
              {t("lge.sign_now")}
            </Button>
          ) : (
            primary === "download" && (
              <Button
                loading={file.isPending}
                onClick={() => file.mutate({ project_id: pid, id: e.id })}
              >
                <Download aria-hidden />
                {t("lge.download_signed")}
              </Button>
            )
          )
        }
        overflow={actions(e).filter(
          (a) => !(a && typeof a === "object" && "id" in a && a.id === primary),
        )}
      />
      {dialogs}
    </>
  );
}

function Draft({ e }: { e: Envelope }) {
  const { pid } = useLegal();
  const settings = useLegalSettings();
  const doc = useOpQuery<DocumentDetail>("legal_documents.get", {
    project_id: pid,
    id: e.document_id,
    version: e.version,
  });
  const failed = [doc, settings].find((q) => q.isError && !q.data);
  return (
    <Page className="gap-5">
      <Head e={e} />
      {failed ? (
        <QueryError error={failed.error} retry={() => failed.refetch()} />
      ) : doc.data && settings.data ? (
        <EnvelopeEditor
          key={e.updated_at}
          detail={doc.data}
          party={null}
          settings={settings.data}
          envelope={e}
        />
      ) : (
        <PageSkeleton />
      )}
    </Page>
  );
}

function Sent({ e }: { e: Envelope }) {
  const { params } = useLegal();
  const provider = useProviders().name;
  return (
    <Page className="gap-5">
      <Head e={e} />
      {(e.error || e.void_reason) && (
        <Alert variant={e.error ? "error" : "default"} role="status">
          <AlertDescription>{e.error ?? e.void_reason}</AlertDescription>
        </Alert>
      )}
      <DetailLayout
        asideLabel={t("lgd.facts")}
        aside={
          <>
            <AsideSection title={t("lgd.facts")}>
              <Facts
                label={t("lgd.facts")}
                rows={[
                  [
                    t("lge.document"),
                    <Link
                      key="d"
                      to="/$org/$project/$env/compliance/legal/documents/$documentId"
                      params={{ ...params, documentId: e.document_id }}
                      search={{ version: e.version }}
                      className={cn(linkClass, "underline underline-offset-2")}
                    >
                      {e.document_number}, {t("lg.version_n", { n: e.version })}
                    </Link>,
                  ],
                  [t("lge.provider"), provider(e.provider)],
                  [
                    t("lge.order"),
                    e.signers.length > 1 &&
                      (e.order === "sequential" ? t("lge.in_turn") : t("lge.at_once")),
                  ],
                  [t("lge.sent_at"), e.sent_at && <Ago key="s" at={e.sent_at} />],
                  [t("lge.completed_at"), e.completed_at && <Ago key="c" at={e.completed_at} />],
                  [
                    t("lgd.expires"),
                    openEnvelope(e.status) && formatDay(e.expires_at?.slice(0, 10)),
                  ],
                  [t("lg.language"), languageName(e.locale)],
                ]}
              />
            </AsideSection>
            {e.message && (
              <AsideSection title={t("lge.message")}>
                <p className="whitespace-pre-wrap break-words text-body">{e.message}</p>
              </AsideSection>
            )}
            {e.sha256 && (
              <AsideSection title={t("lge.signed_fingerprint")}>
                <Mono>{e.sha256}</Mono>
              </AsideSection>
            )}
          </>
        }
      >
        <section aria-label={t("lge.signers")} className="flex min-w-0 flex-col gap-3">
          <h2 className="text-section">{t("lge.signers")}</h2>
          <Panel>
            <ul className="divide-y">
              {[...e.signers]
                .sort((a, b) => a.position - b.position)
                .map((s) => (
                  <SignerRow key={s.id} e={e} s={s} />
                ))}
            </ul>
          </Panel>
        </section>
        {e.status !== "draft" && <Trail envelope={e} />}
      </DetailLayout>
    </Page>
  );
}

/** The time of what this signer did last. */
const last = (s: Signer) => s.signed_at ?? s.declined_at ?? s.opened_at ?? s.notified_at;

function SignerRow({ e, s }: { e: Envelope; s: Signer }) {
  const { pid, canAdmin, canWrite } = useLegal();
  const remind = useOpMutation("legal_envelopes.remind", {
    onSuccess: () => toast.success(t("lge.reminded")),
    onError: (x) => toast.error(x),
  });
  const link = useOpMutation<{ url: string }>("legal_envelopes.signing_url", {
    onError: (x) => toast.error(x),
  });
  const waits = openEnvelope(e.status) && ["notified", "opened", "verified"].includes(s.status);
  const actions: ActionList = [
    canAdmin &&
      waits &&
      !e.embedded &&
      !s.member_id && {
        id: "remind",
        label: t("lge.remind_one"),
        icon: <Bell aria-hidden />,
        pending: remind.isPending,
        onSelect: () => remind.mutateAsync({ project_id: pid, id: e.id, signer_id: s.id }),
      },
    // Ket mails its own links and shows them to nobody
    canWrite &&
      waits &&
      e.embedded &&
      e.provider !== "ket" &&
      !s.member_id && {
        id: "link",
        label: t("lge.copy_link"),
        icon: <Copy aria-hidden />,
        onSelect: () =>
          link.mutateAsync({ project_id: pid, id: e.id, signer_id: s.id }).then(async (r) => {
            await navigator.clipboard.writeText(r.url);
            toast.success(t("lge.link_copied"));
          }),
      },
  ];
  return (
    <ContextMenu
      actions={actions}
      render={<li />}
      className="flex min-h-14 min-w-0 items-center gap-3 px-4 py-2.5"
    >
      <span className="flex min-w-0 flex-1 flex-col">
        <span className="flex min-w-0 items-baseline gap-2">
          <span className="truncate font-medium text-body">{s.name ?? t("lge.hidden_name")}</span>
          <span className="shrink-0 text-meta text-muted-foreground">{lg("role", s.role)}</span>
        </span>
        <span className="truncate text-meta text-muted-foreground">
          {[s.title, s.email].filter(Boolean).join(" · ")}
        </span>
        {s.reason && <span className="break-words text-body">{s.reason}</span>}
      </span>
      <span className="flex shrink-0 flex-col items-end gap-0.5">
        <StatusBadge
          status={s.status}
          tone={SIGNER_TONE[s.status] ?? "neutral"}
          label={s.locked ? t("lge.locked") : lg("sst", s.status)}
        />
        {last(s) && <Ago at={last(s)} className="text-meta text-muted-foreground" />}
      </span>
      <ActionMenu
        size="icon-sm"
        label={t("lge.signer_actions", { name: s.name ?? lg("role", s.role) })}
        actions={actions}
      />
    </ContextMenu>
  );
}
