// `/compliance/legal/documents/$documentId` (22 §11, §13): one legal document. Its text as it was stored (or the
// uploaded PDF), its versions with what changed between two of them, and the facts and variables it is made from.
import { createFileRoute, Link } from "@tanstack/react-router";
import { FileCheck2, FileWarning } from "lucide-react";
import { type FormEvent, type ReactNode, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { AsideSection, DetailLayout, Facts, Mono, SearchTabs } from "@/components/detail";
import { LeaveGuard } from "@/components/legal/leave-guard";
import { DateField } from "@/components/legal/new-document";
import {
  Diff,
  DocStatus,
  DocumentFrame,
  EnvelopeStatus,
  FactChanges,
  linkClass,
  MemberName,
  PartyPicker,
  PdfFrame,
  useFile,
  useLegal,
  VersionPair,
} from "@/components/legal/parts";
import { renderable, useDocumentActions } from "@/components/legal/use-document-actions";
import { cleanVars, missingVars, type Vars, VarsForm } from "@/components/legal/vars-form";
import { Page, PageHeader } from "@/components/page";
import { Ago, Loaded, useSave } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { ActionMenu, copyAction } from "@/components/ui/action-menu";
import { Alert, AlertAction, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Disclosure } from "@/components/ui/disclosure";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Segmented } from "@/components/widgets/look-editor";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { languageName } from "@/lib/dsr";
import { formatDateTime, t } from "@/lib/i18n";
import {
  type DocumentDetail,
  type DocumentVersion,
  type FactChange,
  formatDay,
  type LegalDocument,
  lg,
  type TemplateDetail,
} from "@/lib/legal";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

const TABS = ["document", "versions", "details"] as const;
interface Search {
  tab?: (typeof TABS)[number];
  version?: number;
}

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/documents/$documentId")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    ...((TABS as readonly unknown[]).includes(s.tab) && { tab: s.tab as Search["tab"] }),
    ...(Number(s.version) > 0 && { version: Number(s.version) }),
  }),
  head: () => ({ meta: [{ title: `${t("lg.tab_documents")} · Ket` }] }),
  component: DocumentPage,
});

function DocumentPage() {
  const { pid, base, canRead, canWrite } = useLegal();
  const { documentId } = Route.useParams();
  const { tab = "document", version } = Route.useSearch();
  const q = useOpQuery<DocumentDetail>(
    "legal_documents.get",
    { project_id: pid, id: documentId, version },
    { enabled: canRead },
  );
  const { actions, next, dialogs, busy } = useDocumentActions();
  if (!canRead) return <NoAccess />;
  if (q.isPending) return <PageSkeleton />;
  if (!q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  const { document: d, facts_changes: changes } = q.data;
  const primary = next(d);
  const rest = actions(d).filter(
    (a) => !(a && typeof a === "object" && "id" in a && a.id === primary?.id),
  );
  const render = actions(d).find(
    (a) => a && typeof a === "object" && "id" in a && a.id === "render",
  ) as { onSelect: () => Promise<unknown> } | undefined;
  return (
    <Page className="gap-5">
      <PageHeader
        title={d.title}
        breadcrumb={[{ label: t("nav.legal"), href: base }, { label: d.number }]}
        meta={
          <>
            <DocStatus status={d.status} />
            <span className="font-mono">{d.number}</span>
            {d.current_version > 0 && <span>{t("lg.version_n", { n: d.current_version })}</span>}
            {d.void_reason && <span className="min-w-0 break-words">{d.void_reason}</span>}
          </>
        }
        actions={
          primary?.onSelect && (
            <Button loading={busy} onClick={() => void primary.onSelect?.()}>
              {primary.icon}
              {primary.label}
            </Button>
          )
        }
        overflow={rest}
      />
      <AgentChangeLine type="legal_documents" id={d.id} />
      {d.facts_changed && changes.length > 0 && (
        <Alert variant="warning" role="status" className={popIn}>
          <FileWarning aria-hidden />
          <AlertTitle>{t("lgd.facts_title")}</AlertTitle>
          <AlertDescription>
            <Disclosure
              title={
                changes.length === 1 ? t("lgd.facts_one") : t("lgd.facts_n", { n: changes.length })
              }
              panelClassName="pt-2"
            >
              <FactChanges changes={changes} />
            </Disclosure>
          </AlertDescription>
          {canWrite && render && (
            <AlertAction>
              <Button
                size="xs"
                variant="outline"
                loading={busy}
                onClick={() => void render.onSelect().catch(() => {})}
              >
                <FileCheck2 aria-hidden />
                {t("lgd.render_again")}
              </Button>
            </AlertAction>
          )}
        </Alert>
      )}
      <SearchTabs
        label={t("lgd.parts")}
        tabs={TABS.map((v) => ({
          label: t(`lgd.tab_${v}`),
          search: v === "document" ? {} : { tab: v },
          active: v === tab,
        }))}
      />
      <DetailLayout asideLabel={t("lgd.facts")} aside={<Aside detail={q.data} />}>
        {tab === "document" && <Text detail={q.data} />}
        {tab === "versions" && <Versions d={d} />}
        {tab === "details" && <Details key={d.updated_at} d={d} />}
      </DetailLayout>
      {dialogs}
    </Page>
  );
}

function Text({ detail }: { detail: DocumentDetail }) {
  const { pid, canWrite } = useLegal();
  const { document: d, version: v } = detail;
  const [mode, setMode] = useState<"page" | "pdf">("page");
  const pdf = mode === "pdf" || v?.source === "uploaded";
  const file = useOpQuery<{ data: string | null }>(
    "legal_documents.download",
    { project_id: pid, id: d.id, version: v?.version, inline: true },
    { enabled: pdf && !!v && !detail.masked, staleTime: Number.POSITIVE_INFINITY },
  );
  const render = useSave("legal_documents.render", undefined, t("lgd.rendered"));
  if (!v)
    return (
      <div className="flex h-80 flex-col items-center justify-center gap-3 rounded-xl border border-dashed">
        <p className="text-body text-muted-foreground">{t("lgd.not_rendered")}</p>
        {canWrite && (
          <Button
            variant="outline"
            loading={render.isPending}
            onClick={() => render.mutate({ project_id: pid, id: d.id })}
          >
            <FileCheck2 aria-hidden />
            {t("lgd.render")}
          </Button>
        )}
      </div>
    );
  if (detail.masked)
    return (
      <div className="flex h-80 items-center justify-center rounded-xl border border-dashed px-6 text-center text-body text-muted-foreground">
        {t("lgd.masked")}
      </div>
    );
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <div className="flex min-h-7 flex-wrap items-center justify-between gap-2">
        <span className="text-body text-muted-foreground">
          {v.version === d.current_version ? (
            formatDateTime(v.created_at)
          ) : (
            <>
              {t("lgd.old_version", { n: v.version })}{" "}
              <Link to="." search={{}} className={cn(linkClass, "text-foreground underline")}>
                {t("lgd.show_current")}
              </Link>
            </>
          )}
        </span>
        {v.source === "rendered" && (
          <Segmented
            label={t("lgd.view")}
            value={mode}
            options={[
              ["page", t("lgd.view_page")],
              ["pdf", t("lgd.view_pdf")],
            ]}
            onChange={setMode}
          />
        )}
      </div>
      {pdf ? (
        file.isError ? (
          <QueryError error={file.error} retry={() => file.refetch()} className="" />
        ) : (
          <PdfFrame data={file.data?.data} title={d.title} />
        )
      ) : (
        <DocumentFrame html={detail.html ?? ""} title={d.title} lang={v.locale} />
      )}
    </div>
  );
}

function Versions({ d }: { d: LegalDocument }) {
  const { pid } = useLegal();
  const navigate = Route.useNavigate();
  const file = useFile("legal_documents.download");
  const q = useOpPages<{ versions: DocumentVersion[]; next: string | null }>(
    "legal_documents.versions",
    { project_id: pid, id: d.id, limit: 50 },
  );
  const rows = q.data?.pages.flatMap((p) => p.versions);
  const numbers = (rows ?? []).filter((v) => v.source === "rendered").map((v) => v.version);
  const [pair, setPair] = useState<{ from: number; to: number } | null>(null);
  const shown = pair ?? (numbers.length > 1 ? { from: numbers[1], to: numbers[0] } : null);
  const show = (v: DocumentVersion) =>
    void navigate({ search: v.version === d.current_version ? {} : { version: v.version } });
  const columns: Column<DocumentVersion>[] = [
    {
      id: "version",
      header: t("lg.version"),
      cell: (v) => (
        <span className="flex items-center gap-2">
          <Link
            to="."
            search={v.version === d.current_version ? {} : { version: v.version }}
            className={linkClass}
          >
            {t("lg.version_n", { n: v.version })}
          </Link>
          {v.version === d.published_version && <DocStatus status="published" />}
        </span>
      ),
    },
    {
      id: "note",
      header: t("lg.note"),
      className: "max-w-80",
      title: (v) => v.note ?? undefined,
      cell: (v) => v.note ?? <span className="text-muted-foreground">—</span>,
    },
    {
      id: "pages",
      header: t("lgd.pages"),
      numeric: true,
      defaultHidden: true,
      cell: (v) => v.pages ?? "—",
    },
    { id: "by", header: t("lg.by"), cell: (v) => <MemberName id={v.created_by} /> },
    { id: "at", header: t("lg.created"), cell: (v) => <Ago at={v.created_at} /> },
  ];
  return (
    <>
      <DataGrid
        id="legal-versions"
        label={t("lgd.tab_versions")}
        columns={columns}
        rows={rows}
        loading={q.isPending}
        rowKey={(v) => v.id}
        onOpen={show}
        rowActions={(v) => [
          {
            id: "download",
            label: t("lgd.download"),
            onSelect: () => file.mutateAsync({ project_id: pid, id: d.id, version: v.version }),
          },
          v.source === "rendered" &&
            v.version !== d.current_version && {
              id: "compare",
              label: t("lgd.compare_current"),
              onSelect: () => setPair({ from: v.version, to: d.current_version }),
            },
          copyAction("hash", t("lgd.copy_hash"), v.sha256),
        ]}
        empty={
          <p className="py-8 text-center text-body text-muted-foreground">
            {t("lgd.not_rendered")}
          </p>
        }
        paging={q}
      />
      {shown && (
        <section aria-label={t("lg.compare")} className="flex min-w-0 flex-col gap-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h2 className="text-section">{t("lg.compare")}</h2>
            <VersionPair versions={numbers} {...shown} onChange={setPair} />
          </div>
          <Compare id={d.id} {...shown} />
        </section>
      )}
    </>
  );
}

function Compare({ id, from, to }: { id: string; from: number; to: number }) {
  const { pid } = useLegal();
  const q = useOpQuery<{
    added: number;
    deleted: number;
    facts: FactChange[];
    hunks: Parameters<typeof Diff>[0]["hunks"];
  }>("legal_documents.diff", { project_id: pid, id, from, to });
  return (
    <Loaded q={q}>
      {(diff) => (
        <div className="flex min-w-0 flex-col gap-5">
          <Diff {...diff} />
          {diff.facts.length > 0 && (
            <div className="flex flex-col gap-2">
              <h3 className="font-medium text-body">{t("lgd.facts_between")}</h3>
              <FactChanges changes={diff.facts} />
            </div>
          )}
        </div>
      )}
    </Loaded>
  );
}

interface Draft {
  title: string;
  party_id: string | null;
  locale: string;
  effective_at: string;
  expires_at: string;
  renewal_days: string;
  tags: string;
}
const draftOf = (d: LegalDocument): Draft => ({
  title: d.title,
  party_id: d.party_id,
  locale: d.locale ?? "",
  effective_at: d.effective_at?.slice(0, 10) ?? "",
  expires_at: d.expires_at?.slice(0, 10) ?? "",
  renewal_days: d.renewal_days == null ? "" : String(d.renewal_days),
  tags: d.tags.join(", "),
});

/** What the document is made from. A change of the text makes it a draft until it is rendered again. */
function Details({ d }: { d: LegalDocument }) {
  const { pid, canWrite } = useLegal();
  const start = draftOf(d);
  const [draft, setDraft] = useState(start);
  const [vars, setVars] = useState<Vars>(d.vars as Vars);
  const template = useOpQuery<TemplateDetail>(
    "legal_templates.get",
    { project_id: pid, id: d.template_id ?? "", version: d.template_version ?? undefined },
    { enabled: !!d.template_id },
  );
  const content = template.data?.content;
  const update = useOpMutation<LegalDocument>("legal_documents.update");
  const render = useOpMutation("legal_documents.render");
  const saved = useSave("legal_documents.update");
  const editable = canWrite && ["draft", "ready", "declined", "published"].includes(d.status);
  const set = (p: Partial<Draft>) => setDraft((v) => ({ ...v, ...p }));
  const dirty =
    JSON.stringify(draft) !== JSON.stringify(start) ||
    JSON.stringify(vars) !== JSON.stringify(d.vars);
  const input = () => {
    const now = content ? cleanVars(content, vars) : {};
    const gone = Object.keys(d.vars).filter((k) => !(k in now));
    return {
      project_id: pid,
      id: d.id,
      title: draft.title.trim(),
      ...(draft.party_id && draft.party_id !== d.party_id && { party_id: draft.party_id }),
      ...(draft.locale && draft.locale !== d.locale && { locale: draft.locale }),
      effective_at: draft.effective_at || null,
      expires_at: draft.expires_at || null,
      renewal_days: draft.renewal_days ? Number(draft.renewal_days) : null,
      tags: draft.tags
        .split(",")
        .map((x) => x.trim())
        .filter(Boolean),
      // the Op merges: a cleared one is sent as null
      ...(content && { vars: { ...now, ...Object.fromEntries(gone.map((k) => [k, null])) } }),
    };
  };
  const submit = async (e: FormEvent, again: boolean) => {
    e.preventDefault();
    if (!draft.title.trim()) return;
    if (!again) return saved.mutate(input());
    try {
      if (dirty) await update.mutateAsync(input());
      await render.mutateAsync({ project_id: pid, id: d.id });
      toast.success(t("lgd.rendered"));
    } catch (err) {
      toast.error(err);
    }
  };
  const newer =
    template.data && d.template_version !== null && template.data.version > d.template_version;
  const missing = content ? missingVars(content, vars) : [];
  return (
    <form onSubmit={(e) => void submit(e, false)} className="flex min-w-0 flex-col gap-6">
      {newer && editable && (
        <Alert variant="info" role="status">
          <AlertDescription>
            {t("lgd.newer_template", { n: template.data?.version ?? 0 })}
          </AlertDescription>
          <AlertAction>
            <Button
              type="button"
              size="xs"
              variant="outline"
              loading={saved.isPending}
              onClick={() => saved.mutate({ project_id: pid, id: d.id, update_template: true })}
            >
              {t("lgd.use_template")}
            </Button>
          </AlertAction>
        </Alert>
      )}
      <fieldset disabled={!editable} className="flex min-w-0 flex-col gap-6">
        <div className="grid gap-x-6 gap-y-4 xl:grid-cols-2">
          <Field>
            <FieldLabel>{t("lgd.title")}</FieldLabel>
            <Input
              required
              maxLength={300}
              value={draft.title}
              onChange={(e) => set({ title: e.target.value })}
            />
          </Field>
          {d.audience === "customer" && (
            <Field>
              <FieldLabel>{t("lg.party")}</FieldLabel>
              <PartyPicker
                disabled={!editable}
                value={draft.party_id}
                onChange={(party_id) => set({ party_id })}
              />
            </Field>
          )}
          <DateField
            label={t("lgd.effective")}
            value={draft.effective_at}
            onChange={(effective_at) => set({ effective_at })}
          />
          <DateField
            label={t("lgd.expires")}
            value={draft.expires_at}
            onChange={(expires_at) => set({ expires_at })}
          />
          <Field>
            <FieldLabel>{t("lgd.renewal")}</FieldLabel>
            <Input
              type="number"
              min={1}
              max={365}
              value={draft.renewal_days}
              onChange={(e) => set({ renewal_days: e.target.value })}
            />
          </Field>
          <Field>
            <FieldLabel>{t("lgd.tags")}</FieldLabel>
            <Input
              value={draft.tags}
              placeholder={t("lgd.tags_example")}
              onChange={(e) => set({ tags: e.target.value })}
            />
          </Field>
          {content && Object.keys(content.locales).length > 1 && (
            <Field>
              <FieldLabel>{t("lg.language")}</FieldLabel>
              <Choice
                label={t("lg.language")}
                value={draft.locale || content.default_locale}
                options={Object.keys(content.locales).map((l) => ({ value: l, label: l }))}
                onChange={(locale) => set({ locale })}
              />
            </Field>
          )}
        </div>
        {d.template_id && (
          <Loaded q={template}>
            {(x) =>
              Object.keys(x.content.vars_schema.properties ?? {}).length > 0 && (
                <section aria-label={t("lgd.variables")} className="flex min-w-0 flex-col gap-3">
                  <h2 className="text-section">{t("lgd.variables")}</h2>
                  <VarsForm
                    content={x.content}
                    vars={vars}
                    onChange={setVars}
                    disabled={!editable}
                  />
                </section>
              )
            }
          </Loaded>
        )}
      </fieldset>
      {editable && (
        <div className="flex flex-wrap items-center justify-end gap-2">
          <Button
            type="submit"
            variant={d.template_id ? "outline" : "default"}
            loading={saved.isPending}
            disabled={!dirty}
          >
            {t("common.save")}
          </Button>
          {renderable(d) && (
            <Button
              type="button"
              loading={update.isPending || render.isPending}
              disabled={missing.length > 0 || (!dirty && d.status !== "draft")}
              tooltip={
                missing.length > 0 ? t("lgd.vars_missing", { n: missing.length }) : undefined
              }
              onClick={(e) => void submit(e, true)}
            >
              <FileCheck2 aria-hidden />
              {t("lgd.save_render")}
            </Button>
          )}
        </div>
      )}
      <LeaveGuard dirty={editable && dirty} />
    </form>
  );
}

const Row = ({ children }: { children: ReactNode }) => (
  <span className="flex min-w-0 items-center gap-2">{children}</span>
);

function Aside({ detail }: { detail: DocumentDetail }) {
  const { params } = useLegal();
  const { document: d, version: v, envelope } = detail;
  return (
    <>
      <AsideSection title={t("lgd.facts")}>
        <Facts
          label={t("lgd.facts")}
          rows={[
            [t("lgd.type"), lg("type", d.type)],
            [
              t("lg.party"),
              d.party_id && (
                <Link
                  to="/$org/$project/$env/compliance/legal"
                  params={params}
                  search={{ party: d.party_id }}
                  className={linkClass}
                >
                  {d.party_name}
                </Link>
              ),
            ],
            [
              t("lg.template"),
              d.template_id && (
                <Link
                  to="/$org/$project/$env/compliance/legal/templates/$templateId"
                  params={{ ...params, templateId: d.template_id }}
                  className={linkClass}
                >
                  {t("lg.version_n", { n: d.template_version ?? 0 })}
                </Link>
              ),
            ],
            [t("lg.language"), languageName(v?.locale ?? d.locale ?? "en")],
            [t("lgd.effective"), d.effective_at && formatDay(d.effective_at)],
            [t("lgd.expires"), d.expires_at && formatDay(d.expires_at)],
            [t("lgd.tags"), d.tags.join(", ")],
            [t("lg.by"), <MemberName key="by" id={d.created_by} />],
            [t("lg.created"), <Ago key="at" at={d.created_at} />],
          ]}
        />
      </AsideSection>
      {envelope && (
        <AsideSection title={t("lgd.signing")}>
          <Row>
            <EnvelopeStatus status={envelope.status} />
            <Link
              to="/$org/$project/$env/compliance/legal/signatures/$envelopeId"
              params={{ ...params, envelopeId: envelope.id }}
              className={cn(linkClass, "text-body underline underline-offset-2")}
            >
              {t("lgd.open_envelope")}
            </Link>
          </Row>
        </AsideSection>
      )}
      {d.public_url && d.published_version !== null && <PublicPage id={d.id} url={d.public_url} />}
      {v && (
        <AsideSection title={t("lgd.fingerprint")}>
          <Mono>{v.sha256}</Mono>
        </AsideSection>
      )}
    </>
  );
}

function PublicPage({ id, url }: { id: string; url: string }) {
  const { pid } = useLegal();
  const q = useOpQuery<{
    markdown_url: string;
    pdf_url: string;
    json_url: string;
    subscribe_url: string | null;
    snippets: { link: string; iframe: string; fetch: string };
  }>("legal_documents.public_url", { project_id: pid, id });
  return (
    <AsideSection
      title={t("lgd.public_page")}
      actions={
        q.data && (
          <ActionMenu
            size="icon-xs"
            actions={[
              copyAction("link", t("lgd.copy_link_code"), q.data.snippets.link),
              copyAction("iframe", t("lgd.copy_iframe"), q.data.snippets.iframe),
              copyAction("fetch", t("lgd.copy_fetch"), q.data.snippets.fetch),
              "separator",
              copyAction("pdf", t("lgd.copy_pdf"), q.data.pdf_url),
              copyAction("md", t("lgd.copy_md"), q.data.markdown_url),
              copyAction("json", t("lgd.copy_json"), q.data.json_url),
              !!q.data.subscribe_url &&
                copyAction("subscribe", t("lgd.copy_subscribe"), q.data.subscribe_url),
            ]}
          />
        )
      }
    >
      <a
        href={url}
        target="_blank"
        rel="noreferrer"
        className={cn(linkClass, "block truncate text-body underline underline-offset-2")}
      >
        {url.replace(/^https?:\/\//, "")}
      </a>
    </AsideSection>
  );
}
