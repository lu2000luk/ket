// `/compliance/requests/forms/$formId` (14 §15): the builder of a data request form. Each tab edits one or two parts of
// the draft; what is changed is kept in the page and shown by the preview until "Save draft" (`dsr_forms.update`) or
// "Publish", which saves first.
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useBlocker } from "@tanstack/react-router";
import { useState } from "react";
import { FieldsPanel } from "@/components/compliance/dsr-form/fields-panel";
import { FormPreview, usePreview } from "@/components/compliance/dsr-form/preview";
import { RequestsPanel } from "@/components/compliance/dsr-form/requests-panel";
import {
  LookPanel,
  ProtectionPanel,
  RoutingPanel,
  VerificationPanel,
} from "@/components/compliance/dsr-form/settings-panels";
import { TextsPanel } from "@/components/compliance/dsr-form/texts-panel";
import { useFormActions } from "@/components/compliance/dsr-form/use-form-actions";
import { Choice } from "@/components/data/parts";
import { Page, PageHeader } from "@/components/page";
import { when } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { NumberRoll } from "@/components/ui/number-roll";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type DataRequestForm, type FormParts, languageName, sendable } from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn, popIn } from "@/lib/utils";

const TABS = [
  "requests",
  "fields",
  "verification",
  "texts",
  "look",
  "protection",
  "routing",
] as const;
type Tab = (typeof TABS)[number] | "preview";

export const Route = createFileRoute("/$org/$project/$env/compliance/requests/forms/$formId")({
  validateSearch: (s: Record<string, unknown>): { tab?: Tab } =>
    s.tab === "preview" || (TABS as readonly unknown[]).includes(s.tab)
      ? { tab: s.tab as Tab }
      : {},
  head: () => ({ meta: [{ title: `${t("dsr.tab_forms")} · Ket` }] }),
  component: FormPage,
});

/** The tab that fixes a publish problem (`Ket.DataRequests.Definition.publish_problems/1`). */
const FIX: Record<string, Tab> = {
  no_request_type: "requests",
  no_identity_field: "fields",
  no_requester_check: "fields",
  captcha_integration: "protection",
  notify_integration: "routing",
};

function FormPage() {
  const { project, env } = Route.useRouteContext();
  const { formId } = Route.useParams();
  const q = useOpQuery<DataRequestForm>(
    "dsr_forms.get",
    { env_id: env.id, id: formId },
    { enabled: can(project, "compliance:read") },
  );
  if (!can(project, "compliance:read")) return <NoAccess />;
  if (q.isPending) return <PageSkeleton />;
  if (!q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return <Builder key={formId} stored={q.data} />;
}

function Builder({ stored }: { stored: DataRequestForm }) {
  const { org, project, env } = Route.useRouteContext();
  const params = Route.useParams();
  const { tab: asked } = Route.useSearch();
  const navigate = Route.useNavigate();
  const qc = useQueryClient();
  const api = useApi();
  const canWrite = can(project, "compliance:write");
  const [patch, setPatch] = useState<Partial<FormParts>>({});
  const form: DataRequestForm = { ...stored, ...patch };
  const [picked, setLocale] = useState<string | null>(null);
  const locale = picked && form.locales.includes(picked) ? picked : (form.locales[0] ?? "en");
  const preview = usePreview(env.id, form, patch, locale);
  const dirty = Object.keys(patch).length > 0;
  const tab: Tab = asked ?? "requests";
  const shown = tab === "preview" ? "requests" : tab;
  const goTab = (v: string) =>
    void navigate({ search: v === "requests" ? {} : { tab: v as Tab }, replace: true });
  const set = <K extends keyof FormParts>(part: K, value: FormParts[K]) =>
    setPatch((p) => ({ ...p, [part]: value }));

  const id = { env_id: env.id, id: stored.id };
  /** What the server answered is the form now; what was changed since it was sent stays a change. */
  const took = (f: DataRequestForm, sent: Partial<FormParts>) => {
    qc.setQueryData(
      opQuery(api, "dsr_forms.get", { env_id: env.id, id: params.formId }).queryKey,
      f,
    );
    setPatch((p) =>
      Object.fromEntries(Object.entries(p).filter(([k, v]) => v !== sent[k as keyof FormParts])),
    );
  };
  const update = useOpMutation<DataRequestForm>("dsr_forms.update");
  const publish = useOpMutation<DataRequestForm>("dsr_forms.publish");
  const logo = useOpMutation<DataRequestForm>("dsr_forms.update");
  const [busy, setBusy] = useState<"save" | "publish" | null>(null);
  const run = async (what: "save" | "publish") => {
    setBusy(what);
    try {
      if (dirty) took(await update.mutateAsync({ ...id, ...sendable(patch) }), patch);
      if (what === "publish") took(await publish.mutateAsync(id), {});
      toast.success(what === "save" ? t("dsrf.saved") : t("dsrf.published"));
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(null);
    }
  };
  const saveLogo = async (data: string) => {
    const theme = form.theme;
    try {
      const { logo: _, ...rest } = theme;
      took(
        await logo.mutateAsync({ ...id, theme: sendable({ ...rest, logo_data: data }) }),
        patch.theme ? { theme } : {},
      );
    } catch (e) {
      toast.error(e);
    }
  };

  const blocker = useBlocker({
    // another tab of the builder is no way out
    shouldBlockFn: ({ current, next }) =>
      dirty && canWrite && !busy && current.pathname !== next.pathname,
    enableBeforeUnload: () => dirty && canWrite,
    withResolver: true,
  });
  const { actions, dialogs, getCode } = useFormActions({
    envId: env.id,
    canWrite,
    onRename: (v) => setPatch((p) => ({ ...p, ...v })),
    onDeleted: () =>
      void navigate({
        to: "/$org/$project/$env/compliance/requests/forms",
        params,
        search: {},
        ignoreBlocker: true,
      }),
  });

  const problems = preview.data?.problems ?? stored.problems ?? [];
  const upToDate = stored.status === "published" && !stored.unpublished_changes && !dirty;
  const part = { form, set, locale };
  const defaults = (preview.data?.definition?.strings ?? {}) as Record<string, string>;
  const base = `/${org.slug}/${project.slug}/${env.slug}/compliance/requests`;

  return (
    <Page className="gap-5">
      <PageHeader
        title={form.name}
        breadcrumb={[
          { label: t("nav.requests"), href: base },
          { label: t("dsr.tab_forms"), href: `${base}/forms` },
          { label: form.name },
        ]}
        meta={
          <>
            <StatusBadge
              status={stored.status}
              tone={
                stored.status === "published"
                  ? "success"
                  : stored.status === "closed"
                    ? "warning"
                    : "neutral"
              }
            />
            {!!stored.version && (
              <span title={when(stored.published_at)}>
                {t("dsrf.version")} {stored.version}
              </span>
            )}
            {(dirty || stored.unpublished_changes) && (
              <span>{dirty ? t("dsrf.unsaved") : t("dsrf.unpublished")}</span>
            )}
          </>
        }
        actions={
          <>
            <Button variant="outline" onClick={() => getCode(stored)}>
              {t("dsrf.get_code")}
            </Button>
            {canWrite && (
              <>
                <Button
                  variant="outline"
                  disabled={!dirty || !!busy}
                  loading={busy === "save"}
                  onClick={() => void run("save")}
                >
                  {t("dsrf.save")}
                </Button>
                <PublishButton
                  problems={problems}
                  disabled={upToDate || !!busy}
                  loading={busy === "publish"}
                  label={stored.status === "closed" ? t("dsrf.reopen") : t("dsrf.publish")}
                  shown={shown}
                  onTab={goTab}
                  onPublish={() => void run("publish")}
                />
              </>
            )}
          </>
        }
        overflow={[
          ...actions(form).filter(
            (a) => !(a && typeof a === "object" && "id" in a && a.id === "code"),
          ),
          dirty && {
            id: "discard",
            label: t("dsrf.discard"),
            onSelect: () => setPatch({}),
          },
        ]}
      />
      <div className="flex min-w-0 items-end gap-2 border-b lg:gap-4">
        <Tabs value={tab} onValueChange={(v) => goTab(String(v))} className="min-w-0 flex-1">
          <TabsList className="border-b-0">
            {TABS.map((v) => (
              <TabsTab key={v} value={v}>
                {t(`dsrf.tab_${v}` as MessageKey)}
              </TabsTab>
            ))}
            {/* beside the settings on a wide screen, a tab of its own on a narrow one */}
            <TabsTab value="preview" className="lg:hidden">
              {t("dsrf.preview")}
            </TabsTab>
          </TabsList>
        </Tabs>
        {form.locales.length > 1 && (
          <Choice
            size="sm"
            className="mb-1.5 shrink-0 max-lg:w-24 max-lg:min-w-0"
            label={t("dsrf.language")}
            value={locale}
            options={form.locales.map((l) => ({ value: l, label: languageName(l) }))}
            onChange={setLocale}
          />
        )}
      </div>
      <div className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:items-start xl:grid-cols-[minmax(0,5fr)_minmax(0,6fr)]">
        <form
          aria-label={t("dsrf.editor")}
          onSubmit={(e) => {
            e.preventDefault();
            if (dirty && !busy) void run("save");
          }}
          className={cn(tab === "preview" && "max-lg:hidden")}
        >
          <fieldset disabled={!canWrite} className="flex min-w-0 flex-col gap-6">
            {shown === "requests" && <RequestsPanel {...part} defaults={defaults} />}
            {shown === "fields" && <FieldsPanel {...part} defaults={defaults} />}
            {shown === "verification" && <VerificationPanel {...part} />}
            {shown === "texts" && (
              <TextsPanel {...part} onLocale={setLocale} preview={preview.data} />
            )}
            {shown === "look" && (
              <LookPanel
                {...part}
                onLogo={(data) => void saveLogo(data)}
                savingLogo={logo.isPending}
              />
            )}
            {shown === "protection" && (
              <ProtectionPanel {...part} orgId={org.id} projectId={project.id} />
            )}
            {shown === "routing" && (
              <RoutingPanel {...part} orgId={org.id} projectId={project.id} />
            )}
          </fieldset>
        </form>
        <div className={cn("min-w-0 lg:sticky lg:top-6", tab !== "preview" && "max-lg:hidden")}>
          <FormPreview p={preview} />
        </div>
      </div>
      {dialogs}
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

/**
 * Publishes, or opens the list of what stops it. The count sits on the button's corner, so nothing on the page moves
 * when the preview's answer brings a problem or takes the last one away.
 */
function PublishButton({
  problems,
  disabled,
  loading,
  label,
  shown,
  onTab,
  onPublish,
}: {
  problems: { code?: string; message?: string }[];
  disabled: boolean;
  loading: boolean;
  label: string;
  shown: Tab;
  onTab: (tab: Tab) => void;
  onPublish: () => void;
}) {
  const params = Route.useParams();
  const [open, setOpen] = useState(false);
  const n = problems.length;
  // the last one is fixed: a later one must not open the list by itself
  if (open && n === 0) setOpen(false);
  return (
    <Popover
      open={open}
      onOpenChange={(o) => {
        if (o && n === 0) onPublish();
        else setOpen(o);
      }}
    >
      <PopoverTrigger
        disabled={loading || (disabled && n === 0)}
        // without problems it opens nothing
        {...(n === 0 && { "aria-haspopup": undefined, "aria-expanded": undefined })}
        aria-label={
          n === 0
            ? undefined
            : `${label}, ${n === 1 ? t("dsrf.problem") : t("dsrf.problems_n", { n })}`
        }
        render={<Button loading={loading} />}
      >
        {label}
        {n > 0 && (
          <span
            className={cn(
              popIn,
              "-top-2 -right-2 absolute flex h-4 min-w-4 items-center justify-center rounded-full bg-warning-foreground px-1 text-background text-micro tabular-nums ring-2 ring-background",
            )}
          >
            <NumberRoll>{String(n)}</NumberRoll>
          </span>
        )}
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-88">
        <PopoverTitle className="mb-3 text-section">{t("dsrf.problems")}</PopoverTitle>
        <ul className="flex flex-col gap-3 text-body">
          {problems.map((p) => {
            const at = FIX[p.code ?? ""];
            return (
              <li key={p.code} className="flex items-start justify-between gap-3">
                <span className="min-w-0 break-words">{problemText(p)}</span>
                {at && at !== shown && (
                  <Button
                    size="xs"
                    variant="outline"
                    onClick={() => {
                      setOpen(false);
                      onTab(at);
                    }}
                  >
                    {t("dsrf.fix")}
                  </Button>
                )}
                {p.code === "no_email_channel" && (
                  <Button
                    size="xs"
                    variant="outline"
                    render={<Link to="/$org/$project/$env/messaging/channels" params={params} />}
                  >
                    {t("dsrf.fix")}
                  </Button>
                )}
              </li>
            );
          })}
        </ul>
      </PopoverPopup>
    </Popover>
  );
}

/** A publish problem in the words of this page; the server's own for one it does not know. */
function problemText(p: { code?: string; message?: string }): string {
  return (t(`dsrf.pr_${p.code}` as MessageKey) as string | undefined) ?? p.message ?? "";
}
