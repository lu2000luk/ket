// `/compliance/legal/pages/$pageId` (22 §16, §27): the builder of a request page. Each tab edits parts of the draft;
// what is changed is kept in the page and shown by the preview until "Save draft" or "Publish", which saves first.
import { keepPreviousData, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useBlocker } from "@tanstack/react-router";
import { useState } from "react";
import {
  FormPreview,
  type PreviewState,
  useSettled,
} from "@/components/compliance/dsr-form/preview";
import { PublishButton } from "@/components/compliance/dsr-form/publish-button";
import { LookPanel } from "@/components/compliance/dsr-form/settings-panels";
import { Choice } from "@/components/data/parts";
import {
  DeliveryPanel,
  DocumentsPanel,
  FieldsPanel,
  ProtectionPanel,
  TextsPanel,
  VerificationPanel,
} from "@/components/legal/page-panels";
import { useLegal } from "@/components/legal/parts";
import { usePageActions } from "@/components/legal/use-page-actions";
import { Page, PageHeader } from "@/components/page";
import { when } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import { ConfirmDialog } from "@/components/ui/confirm-dialog";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { opQuery, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { type DataRequestForm, languageName, sendable } from "@/lib/dsr";
import { type MessageKey, t } from "@/lib/i18n";
import { lgOptions } from "@/lib/legal";
import {
  FIX,
  PAGE_TABS,
  PAGE_TONE,
  type PageParts,
  type PagePreview,
  type PageTabId,
  PREVIEW_PAGES,
  type RequestPage,
} from "@/lib/legal-page";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

type Tab = PageTabId | "preview";

export const Route = createFileRoute("/$org/$project/$env/compliance/legal/pages/$pageId")({
  validateSearch: (s: Record<string, unknown>): { tab?: Tab } =>
    s.tab === "preview" || (PAGE_TABS as readonly unknown[]).includes(s.tab)
      ? { tab: s.tab as Tab }
      : {},
  head: () => ({ meta: [{ title: `${t("lg.tab_pages")} · Ket` }] }),
  component: PageEditor,
});

function PageEditor() {
  const { pid, canRead } = useLegal();
  const { pageId } = Route.useParams();
  const q = useOpQuery<RequestPage>(
    "legal_request_pages.get",
    { project_id: pid, id: pageId },
    { enabled: canRead },
  );
  if (!canRead) return <NoAccess />;
  if (q.isPending) return <PageSkeleton />;
  if (!q.data) return <QueryError error={q.error} retry={() => q.refetch()} />;
  return <Builder key={pageId} stored={q.data} />;
}

/** The draft as the server would send it, once typing stops. */
function usePagePreview(
  page: RequestPage,
  patch: Partial<PageParts>,
  locale: string,
): PreviewState<PagePreview> {
  const { pid, canAdmin } = useLegal();
  const [step, setStep] = useState("form");
  const [scheme, setScheme] = useState(page.theme.scheme === "dark" ? "dark" : "light");
  const draft = useSettled(patch, 300);
  const q = useOpQuery<PagePreview>(
    "legal_request_pages.preview",
    {
      project_id: pid,
      id: page.id,
      locale,
      page: step,
      scheme,
      ...(Object.keys(draft).length ? { draft: sendable(draft) } : {}),
    },
    { placeholderData: keepPreviousData, retry: false, enabled: canAdmin },
  );
  // an error drops the placeholder: the last good page stays under the message
  const [last, setLast] = useState<PagePreview>();
  if (q.data && q.data !== last) setLast(q.data);
  return {
    data: q.data ?? last,
    error: q.isError ? q.error : null,
    page: step,
    setPage: setStep,
    scheme,
    setScheme,
    retry: () => void q.refetch(),
  };
}

function Builder({ stored }: { stored: RequestPage }) {
  const { pid, org, project, env, base, params, canAdmin } = useLegal();
  const { tab: asked } = Route.useSearch();
  const navigate = Route.useNavigate();
  const qc = useQueryClient();
  const api = useApi();
  const [patch, setPatch] = useState<Partial<PageParts>>({});
  const page: RequestPage = { ...stored, theme: stored.theme ?? {}, ...patch };
  const [picked, setLocale] = useState<string | null>(null);
  const locale = picked && page.locales.includes(picked) ? picked : (page.locales[0] ?? "en");
  const preview = usePagePreview(page, patch, locale);
  const dirty = Object.keys(patch).length > 0;
  const tab: Tab = asked ?? "documents";
  const shown = tab === "preview" ? "documents" : tab;
  const goTab = (v: string) =>
    void navigate({ search: v === "documents" ? {} : { tab: v as Tab }, replace: true });
  const set = <K extends keyof PageParts>(part: K, value: PageParts[K]) =>
    setPatch((p) => ({ ...p, [part]: value }));

  const id = { project_id: pid, id: stored.id };
  /** What the server answered is the page now; what was changed since it was sent stays a change. */
  const took = (p: RequestPage, sent: Partial<PageParts>) => {
    qc.setQueryData(opQuery(api, "legal_request_pages.get", id).queryKey, p);
    setPatch((now) =>
      Object.fromEntries(Object.entries(now).filter(([k, v]) => v !== sent[k as keyof PageParts])),
    );
  };
  const update = useOpMutation<RequestPage>("legal_request_pages.update");
  const publish = useOpMutation<RequestPage>("legal_request_pages.publish");
  const logo = useOpMutation<RequestPage>("legal_request_pages.update");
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
    const theme = page.theme;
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
      dirty && canAdmin && !busy && current.pathname !== next.pathname,
    enableBeforeUnload: () => dirty && canAdmin,
    withResolver: true,
  });
  const { actions, dialogs, getCode } = usePageActions({
    onRename: (v) => setPatch((p) => ({ ...p, ...v })),
    onDeleted: () =>
      void navigate({
        to: "/$org/$project/$env/compliance/legal/pages",
        params,
        ignoreBlocker: true,
      }),
  });

  const problems = preview.data?.problems ?? [];
  const upToDate = stored.status === "published" && !stored.changed && !dirty;
  const part = { page, set, locale };
  const channels = `/${org.slug}/${project.slug}/${env.slug}/messaging/channels`;

  return (
    <Page className="gap-5">
      <PageHeader
        title={page.name}
        breadcrumb={[
          { label: t("nav.legal"), href: base },
          { label: t("lg.tab_pages"), href: `${base}/pages` },
          { label: page.name },
        ]}
        meta={
          <>
            <StatusBadge status={stored.status} tone={PAGE_TONE[stored.status]} />
            {!!stored.version && (
              <span title={when(stored.published_at)}>
                {t("dsrf.version")} {stored.version}
              </span>
            )}
            {(dirty || (stored.changed && stored.status !== "draft")) && (
              <span>{dirty ? t("dsrf.unsaved") : t("dsrf.unpublished")}</span>
            )}
          </>
        }
        actions={
          <>
            <Button variant="outline" onClick={() => getCode(stored)}>
              {t("dsrf.get_code")}
            </Button>
            {canAdmin && (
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
                  problems={problems.map((p) => {
                    const at = FIX[p.code];
                    return {
                      key: `${p.code}${p.message}`,
                      text: problemText(p),
                      ...(at === "channels"
                        ? { href: channels }
                        : at && at !== shown && { onFix: () => goTab(at) }),
                    };
                  })}
                  disabled={upToDate || !!busy}
                  loading={busy === "publish"}
                  label={stored.status === "closed" ? t("dsrf.reopen") : t("dsrf.publish")}
                  onPublish={() => void run("publish")}
                />
              </>
            )}
          </>
        }
        overflow={[
          ...actions(page).filter(
            (a) => !(a && typeof a === "object" && "id" in a && a.id === "code"),
          ),
          dirty && { id: "discard", label: t("dsrf.discard"), onSelect: () => setPatch({}) },
        ]}
      />
      <div className="flex min-w-0 items-end gap-2 border-b lg:gap-4">
        <Tabs value={tab} onValueChange={(v) => goTab(String(v))} className="min-w-0 flex-1">
          <TabsList className="border-b-0">
            {PAGE_TABS.map((v) => (
              <TabsTab key={v} value={v}>
                {t(`lgb.tab_${v}` as MessageKey)}
              </TabsTab>
            ))}
            {/* beside the settings on a wide screen, a tab of its own on a narrow one */}
            <TabsTab value="preview" className="lg:hidden">
              {t("dsrf.preview")}
            </TabsTab>
          </TabsList>
        </Tabs>
        {page.locales.length > 1 && (
          <Choice
            size="sm"
            className="mb-1.5 shrink-0 max-lg:w-24 max-lg:min-w-0"
            label={t("dsrf.language")}
            value={locale}
            options={page.locales.map((l) => ({ value: l, label: languageName(l) }))}
            onChange={setLocale}
          />
        )}
      </div>
      <div className="flex min-w-0 flex-col gap-6 lg:grid lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)] lg:items-start xl:grid-cols-[minmax(0,5fr)_minmax(0,6fr)]">
        <form
          aria-label={t("lgb.editor")}
          onSubmit={(e) => {
            e.preventDefault();
            if (dirty && !busy) void run("save");
          }}
          className={cn(tab === "preview" && "max-lg:hidden")}
        >
          <fieldset disabled={!canAdmin} className="flex min-w-0 flex-col gap-6">
            {shown === "documents" && <DocumentsPanel {...part} />}
            {shown === "fields" && <FieldsPanel {...part} />}
            {shown === "verification" && <VerificationPanel {...part} />}
            {shown === "texts" && (
              <TextsPanel {...part} onLocale={setLocale} preview={preview.data} />
            )}
            {shown === "look" && (
              <LookPanel
                form={page as unknown as DataRequestForm}
                set={set as never}
                locale={locale}
                onLogo={(data) => void saveLogo(data)}
                savingLogo={logo.isPending}
              />
            )}
            {shown === "protection" && <ProtectionPanel {...part} />}
            {shown === "delivery" && <DeliveryPanel {...part} />}
          </fieldset>
        </form>
        <div className={cn("min-w-0 lg:sticky lg:top-6", tab !== "preview" && "max-lg:hidden")}>
          {canAdmin ? (
            <FormPreview p={preview} pages={lgOptions("step", PREVIEW_PAGES)} />
          ) : (
            <NoAccess />
          )}
        </div>
      </div>
      {dialogs}
      <ConfirmDialog
        open={blocker.status === "blocked"}
        onOpenChange={(o) => !o && blocker.reset?.()}
        title={t("dsrf.leave_title")}
        description={t("lgb.leave_body")}
        confirmLabel={t("dsrf.leave")}
        onConfirm={() => blocker.proceed?.()}
      />
    </Page>
  );
}

/** A publish problem in the words of this page; the server's own where it names the document or the variable. */
const problemText = (p: { code: string; message: string }): string =>
  (t(`lgb.pr_${p.code}` as MessageKey) as string | undefined) ?? p.message;
