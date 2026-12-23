// `/compliance/legal/templates/$templateId` (22 §12): one legal template. What is changed stays in the page (and in the
// preview) until "Save draft"; "Publish" saves first and makes the next version. Built-in and repository texts are
// read here and copied to be changed.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useBlocker } from "@tanstack/react-router";
import { CopyPlus, FilePlus2, Sparkles, Trash2 } from "lucide-react";
import { type FormEvent, useState } from "react";
import { AgentChangeLine } from "@/components/agent/change-line";
import { Choice } from "@/components/data/parts";
import { type Column, DataGrid } from "@/components/data-grid";
import { SearchTabs } from "@/components/detail";
import { ErrorFix } from "@/components/error-fix";
import { Answer } from "@/components/legal/assist";
import { type NewTemplate, NewTemplateDialog } from "@/components/legal/new-template";
import { Diff, MemberName, useLegal, VersionPair } from "@/components/legal/parts";
import { TemplateEditor } from "@/components/legal/template-editor";
import { Page, PageHeader } from "@/components/page";
import {
  Ago,
  Loaded,
  Section,
  SettingsForm,
  SettingsGrid,
  useSave,
} from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Sheet,
  SheetBody,
  SheetFooter,
  SheetHeader,
  SheetPopup,
  SheetTitle,
} from "@/components/ui/sheet";
import { Skeleton } from "@/components/ui/skeleton";
import { Switch } from "@/components/ui/switch";
import { Textarea } from "@/components/ui/textarea";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { useOpPages } from "@/lib/data";
import { languageName } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import {
  type AssistResult,
  AUDIENCES,
  DOC_TYPES,
  type LintError,
  lg,
  lgOptions,
  lintErrors,
  type TemplateContent,
  type TemplateDetail,
} from "@/lib/legal";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

const TABS = ["editor", "versions", "settings"] as const;
type Tab = (typeof TABS)[number];

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/templates/$templateId")({
  validateSearch: (s: Record<string, unknown>): { tab?: Tab } =>
    (TABS as readonly unknown[]).includes(s.tab) ? { tab: s.tab as Tab } : {},
  head: () => ({ meta: [{ title: `${t("lg.tab_templates")} · Ket` }] }),
  component: TemplatePage,
});

function TemplatePage() {
  const { pid, canRead } = useLegal();
  const { templateId } = Route.useParams();
  const q = useOpQuery<TemplateDetail>(
    "legal_templates.get",
    { project_id: pid, id: templateId },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  if (q.isPending) return <PageSkeleton />;
  if (!q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return <Template key={templateId} stored={q.data} />;
}

function Template({ stored }: { stored: TemplateDetail }) {
  const { pid, project, base, params, canWrite, canDelete } = useLegal();
  const { templateId } = Route.useParams();
  const { tab = "editor" } = Route.useSearch();
  const navigate = Route.useNavigate();
  const qc = useQueryClient();
  const api = useApi();
  const [draft, setDraft] = useState<TemplateContent | null>(null);
  const content = draft ?? stored.content;
  const dirty = draft !== null && JSON.stringify(draft) !== JSON.stringify(stored.content);
  const own = stored.source === "stored";
  const editable = own && canWrite;
  const [saveErrors, setSaveErrors] = useState<LintError[]>([]);
  const [publishing, setPublishing] = useState(false);
  const [creating, setCreating] = useState<NewTemplate | null>(null);
  const [drafting, setDrafting] = useState(false);
  const change = (c: TemplateContent) => {
    setDraft(c);
    if (saveErrors.length) setSaveErrors([]);
  };
  const id = { project_id: pid, id: stored.id };
  const update = useOpMutation<TemplateDetail>("legal_templates.update");
  const publish = useOpMutation<TemplateDetail>("legal_templates.publish");
  const remove = useSave(
    "legal_templates.delete",
    () =>
      void navigate({
        to: "/$org/$project/$env/compliance/legal/templates",
        params,
        ignoreBlocker: true,
      }),
    t("lgt.deleted"),
  );
  const busy = update.isPending || publish.isPending;
  const took = (r: TemplateDetail, sent: TemplateContent | null) => {
    qc.setQueryData(
      opQuery(api, "legal_templates.get", { project_id: pid, id: templateId }).queryKey,
      r,
    );
    // what was typed while it was saved stays a change
    setDraft((d) => (d === sent ? null : d));
  };
  const refused = (e: unknown) => {
    const list = lintErrors(e);
    if (list.length === 0) return toast.error(e);
    setSaveErrors(list);
    toast.error(new Error(t("lgt.refused", { n: list.length })));
  };
  const save = async (): Promise<boolean> => {
    if (!dirty) return true;
    try {
      took(await update.mutateAsync({ ...id, content }), draft);
      return true;
    } catch (e) {
      refused(e);
      return false;
    }
  };
  const blocker = useBlocker({
    shouldBlockFn: ({ current, next }) => dirty && !busy && current.pathname !== next.pathname,
    enableBeforeUnload: () => dirty,
    withResolver: true,
  });
  const upToDate = !dirty && !stored.has_draft;
  return (
    <Page className="gap-5">
      <PageHeader
        title={stored.name}
        breadcrumb={[
          { label: t("nav.legal"), href: base },
          { label: t("lg.tab_templates"), href: `${base}/templates` },
          { label: stored.name },
        ]}
        meta={
          <>
            <span className="font-mono">{stored.key}</span>
            <span>{lg("type", stored.type)}</span>
            {!own && <Badge variant="secondary">{lg("src", stored.source)}</Badge>}
            <span>
              {stored.version > 0
                ? t("lg.version_n", { n: stored.version })
                : t("lgt.never_published")}
            </span>
            {(dirty || stored.has_draft) && (
              <span>{dirty ? t("dsrf.unsaved") : t("lgt.draft")}</span>
            )}
          </>
        }
        actions={
          editable ? (
            <>
              <Button
                variant="outline"
                disabled={!dirty || busy}
                loading={update.isPending}
                onClick={() => void save().then((ok) => ok && toast.success(t("dsrf.saved")))}
              >
                {t("dsrf.save")}
              </Button>
              <Button disabled={upToDate || busy} onClick={() => setPublishing(true)}>
                {t("lgd.publish")}
              </Button>
            </>
          ) : (
            canWrite && (
              <Button onClick={() => setCreating({ copy: stored })}>
                <CopyPlus aria-hidden />
                {t("lgt.duplicate_edit")}
              </Button>
            )
          )
        }
        overflow={[
          editable &&
            can(project, "agent:read") && {
              id: "draft",
              label: t("lgt.write_with"),
              icon: <Sparkles aria-hidden />,
              onSelect: () => setDrafting(true),
            },
          canWrite &&
            stored.version > 0 && {
              id: "document",
              label: t("lgt.new_document"),
              icon: <FilePlus2 aria-hidden />,
              href: `${base}?new=1&template=${stored.id}`,
            },
          editable && {
            id: "duplicate",
            label: t("lgt.duplicate"),
            icon: <CopyPlus aria-hidden />,
            onSelect: () => setCreating({ copy: stored }),
          },
          dirty && { id: "discard", label: t("dsrf.discard"), onSelect: () => setDraft(null) },
          own &&
            canDelete && {
              id: "delete",
              label: t("lgt.delete"),
              icon: <Trash2 aria-hidden />,
              destructive: true,
              confirm: {
                title: t("lgt.delete_title", { name: stored.name }),
                description: t("lgt.delete_body"),
              },
              onSelect: () => remove.mutateAsync(id),
            },
        ]}
      />
      <AgentChangeLine type="legal_templates" id={stored.id} />
      <SearchTabs
        label={t("lgd.parts")}
        tabs={TABS.map((v) => ({
          label: t(`lgt.tab_${v}`),
          search: v === "editor" ? {} : { tab: v },
          active: v === tab,
        }))}
      />
      {/* kept while another tab shows, with its undo steps */}
      <div hidden={tab !== "editor"}>
        <TemplateEditor
          template={stored}
          content={content}
          onChange={change}
          readOnly={!editable}
          saveErrors={saveErrors}
        />
      </div>
      {tab === "versions" && <Versions template={stored} />}
      {tab === "settings" && <TemplateSettings template={stored} editable={editable} />}
      <PublishDialog
        open={publishing}
        onOpenChange={setPublishing}
        pending={busy}
        next={stored.version + 1}
        onPublish={async (note) => {
          if (!(await save())) return setPublishing(false);
          try {
            took(await publish.mutateAsync({ ...id, ...(note && { note }) }), null);
            toast.success(t("lgt.published"));
          } catch (e) {
            refused(e);
          }
          setPublishing(false);
        }}
      />
      <NewTemplateDialog
        value={creating}
        onClose={() => setCreating(null)}
        onCreated={(x) => {
          setCreating(null);
          void navigate({
            to: "/$org/$project/$env/compliance/legal/templates/$templateId",
            params: { ...params, templateId: x.id },
          });
        }}
      />
      {editable && (
        <DraftSheet
          open={drafting}
          template={stored}
          content={content}
          before={save}
          onClose={() => setDrafting(false)}
          onUse={(c) => {
            change(c);
            setDrafting(false);
            void navigate({ search: {}, replace: true });
          }}
        />
      )}
      <ConfirmDialog
        open={blocker.status === "blocked"}
        onOpenChange={(o) => !o && blocker.reset?.()}
        title={t("dsrf.leave_title")}
        description={t("dsrf.leave_body")}
        confirmLabel={t("dsrf.leave")}
        onConfirm={() => blocker.proceed?.()}
      />
    </Page>
  );
}

function PublishDialog({
  open,
  onOpenChange,
  next,
  pending,
  onPublish,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  next: number;
  pending: boolean;
  onPublish: (note: string) => Promise<void>;
}) {
  const [note, setNote] = useState("");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    void onPublish(note.trim()).then(() => setNote(""));
  };
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{t("lgt.publish_title", { n: next })}</DialogTitle>
        </DialogHeader>
        <form onSubmit={submit}>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("lgd.change_note")}</FieldLabel>
              <Input
                autoFocus
                maxLength={500}
                value={note}
                onChange={(e) => setNote(e.target.value)}
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button type="button" variant="outline" />}>
              {t("common.cancel")}
            </DialogClose>
            <Button type="submit" loading={pending}>
              {t("lgd.publish")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

interface TemplateVersion {
  version: number;
  note: string | null;
  commit: string | null;
  created_at: string;
  created_by: string | null;
}

function Versions({ template }: { template: TemplateDetail }) {
  const { pid } = useLegal();
  const q = useOpPages<{ versions: TemplateVersion[]; next: string | null }>(
    "legal_templates.versions",
    { project_id: pid, id: template.id, limit: 50 },
  );
  const rows = q.data?.pages.flatMap((p) => p.versions);
  const numbers = (rows ?? []).map((v) => v.version);
  const [pair, setPair] = useState<{ from: number; to: number } | null>(null);
  const shown = pair ?? (numbers.length > 1 ? { from: numbers[1], to: numbers[0] } : null);
  const locales = Object.keys(template.content.locales);
  const [locale, setLocale] = useState(template.content.default_locale);
  const columns: Column<TemplateVersion>[] = [
    {
      id: "version",
      header: t("lg.version"),
      cell: (v) => <span className="tabular-nums">{t("lg.version_n", { n: v.version })}</span>,
    },
    {
      id: "note",
      header: t("lg.note"),
      className: "max-w-96",
      title: (v) => v.note ?? undefined,
      cell: (v) => v.note ?? <span className="text-muted-foreground">—</span>,
    },
    {
      id: "by",
      header: t("lg.by"),
      cell: (v) =>
        v.commit ? (
          <span className="font-mono text-mono">{v.commit.slice(0, 8)}</span>
        ) : (
          <MemberName id={v.created_by} />
        ),
    },
    { id: "at", header: t("lgt.published_at"), cell: (v) => <Ago at={v.created_at} /> },
  ];
  return (
    <div className="flex min-w-0 flex-col gap-8">
      <DataGrid
        id="legal-template-versions"
        label={t("lgt.tab_versions")}
        columns={columns}
        rows={rows}
        loading={q.isPending}
        rowKey={(v) => String(v.version)}
        rowActions={(v) => [
          v.version !== template.version && {
            id: "compare",
            label: t("lgd.compare_current"),
            onSelect: () => setPair({ from: v.version, to: template.version }),
          },
        ]}
        empty={
          <p className="py-8 text-center text-body text-muted-foreground">
            {t("lgt.never_published")}
          </p>
        }
        paging={q}
      />
      {shown && (
        <section aria-label={t("lg.compare")} className="flex min-w-0 flex-col gap-3">
          <div className="flex flex-wrap items-center gap-2">
            <h2 className="me-auto text-section">{t("lg.compare")}</h2>
            {locales.length > 1 && (
              <Choice
                size="sm"
                label={t("lg.language")}
                value={locale}
                options={locales.map((l) => ({ value: l, label: languageName(l) }))}
                onChange={setLocale}
              />
            )}
            <VersionPair versions={numbers} {...shown} onChange={setPair} />
          </div>
          <Compare id={template.id} locale={locale} {...shown} />
        </section>
      )}
    </div>
  );
}

function Compare(props: { id: string; from: number; to: number; locale: string }) {
  const { pid } = useLegal();
  const q = useOpQuery<Parameters<typeof Diff>[0] & { vars_changed: boolean }>(
    "legal_templates.diff",
    { project_id: pid, ...props },
  );
  return (
    <Loaded q={q}>
      {(d) => (
        <div className="flex min-w-0 flex-col gap-3">
          <Diff hunks={d.hunks} added={d.added} deleted={d.deleted} />
          {d.vars_changed && (
            <p className="text-body text-muted-foreground">{t("lgt.vars_changed")}</p>
          )}
        </div>
      )}
    </Loaded>
  );
}

function TemplateSettings({
  template: x,
  editable,
}: {
  template: TemplateDetail;
  editable: boolean;
}) {
  const { pid, canAdmin } = useLegal();
  const save = useSave<TemplateDetail>("legal_templates.update");
  const [asking, setAsking] = useState(false);
  const scripts = (on: boolean) => save.mutateAsync({ project_id: pid, id: x.id, script_send: on });
  return (
    <SettingsGrid>
      <Section title={t("lg.template")}>
        <SettingsForm
          key={x.updated_at}
          fields={[
            { name: "name", label: t("dsrf.name"), kind: "text", required: true },
            {
              name: "type",
              label: t("lgd.type"),
              kind: "select",
              options: lgOptions("type", DOC_TYPES),
            },
            {
              name: "audience",
              label: t("lg.audience"),
              kind: "select",
              options: lgOptions("aud", AUDIENCES),
            },
          ]}
          value={x as unknown as Record<string, unknown>}
          disabled={!editable}
          pending={save.isPending}
          onSave={(v) => save.mutate({ project_id: pid, id: x.id, ...v })}
        />
      </Section>
      {x.audience === "customer" && (
        <Section title={t("lgt.scripts")}>
          <div className="flex items-center justify-between gap-3">
            <span className="font-medium text-body">{t("lgt.script_send")}</span>
            <Switch
              aria-label={t("lgt.script_send")}
              disabled={!canAdmin || save.isPending}
              checked={x.script_send}
              // switching it on lets documents leave without anybody looking: asked first
              onCheckedChange={(on) => (on ? setAsking(true) : void scripts(false).catch(() => {}))}
            />
          </div>
          <ConfirmDialog
            open={asking}
            onOpenChange={setAsking}
            title={t("lgt.script_send_title", { name: x.name })}
            description={t("lgt.script_send_body")}
            confirmLabel={t("lgt.script_send_allow")}
            destructive={false}
            onConfirm={() => scripts(true)}
          />
        </Section>
      )}
    </SettingsGrid>
  );
}

/** The helper writes or changes the text; its answer is compared with the text in the editor and put there. */
function DraftSheet({
  open,
  template,
  content,
  before,
  onClose,
  onUse,
}: {
  open: boolean;
  template: TemplateDetail;
  content: TemplateContent;
  /** saves what the editor holds: the helper reads the saved draft */
  before: () => Promise<boolean>;
  onClose: () => void;
  onUse: (c: TemplateContent) => void;
}) {
  const { pid, env } = useLegal();
  const [prompt, setPrompt] = useState("");
  const run = useOpMutation<AssistResult>("legal_assist.run");
  const r = run.data;
  const next = r?.content as unknown as Partial<TemplateContent> | null | undefined;
  return (
    <Sheet open={open} onOpenChange={(o) => !o && onClose()}>
      <SheetPopup size="lg">
        <SheetHeader>
          <SheetTitle>{t("lgt.write_with")}</SheetTitle>
        </SheetHeader>
        <SheetBody className="flex flex-col gap-5">
          <Field>
            <FieldLabel>{t("lgt.instruction")}</FieldLabel>
            <Textarea
              rows={3}
              maxLength={8000}
              value={prompt}
              placeholder={t("lgt.instruction_example")}
              onChange={(e) => setPrompt(e.target.value)}
            />
          </Field>
          <div aria-live="polite" aria-busy={run.isPending} className="flex flex-col gap-5">
            {run.isPending ? (
              <div role="status" aria-label={t("lga.working")} className="flex flex-col gap-3">
                <Skeleton className="h-4 w-3/4" />
                <Skeleton className="h-40 w-full" />
              </div>
            ) : (
              r && (
                <>
                  {r.change_summary && <p className="text-body">{r.change_summary}</p>}
                  {r.diff && (
                    <Diff hunks={r.diff.hunks} added={r.diff.added} deleted={r.diff.deleted} />
                  )}
                  <Answer r={r} />
                </>
              )
            )}
            {!run.isPending && <ErrorFix error={run.error} />}
          </div>
        </SheetBody>
        <SheetFooter>
          <Button
            type="button"
            variant={next ? "outline" : "default"}
            loading={run.isPending}
            disabled={!prompt.trim()}
            onClick={() =>
              void before().then(
                (ok) =>
                  ok &&
                  run.mutate({
                    project_id: pid,
                    env_id: env.id,
                    task: "draft",
                    template_id: template.id,
                    prompt: prompt.trim(),
                  }),
              )
            }
          >
            <Sparkles aria-hidden />
            {r ? t("lga.again") : t("lgt.write")}
          </Button>
          {next?.locales && (
            <Button type="button" onClick={() => onUse({ ...content, ...next })}>
              {t("lgt.use_text")}
            </Button>
          )}
        </SheetFooter>
      </SheetPopup>
    </Sheet>
  );
}
