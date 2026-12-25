// UI Kit item editor (19 §13.3–§13.5): the item's files on a branch as a working set (file tree, Monaco with the kit
// types and Tailwind completion), compiled on the server as you type (⌘B now) with problems and the size against
// the budget, the live preview, Save (⌘S, a commit on the branch), Deploy (the saved files onto `env/<env>`, a deploy
// request in protected envs) and Bind; Locales, Variants and History views; "Preview on my site" and Get code. The
// right column switches between the preview and the agent (19 §12, "Edit with agent"; "Create with agent" lands here
// with its prompt and site screenshot from the gallery).
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import {
  Code2,
  CopyPlus,
  FilePlus2,
  Hammer,
  Link2,
  PanelLeftClose,
  PanelLeftOpen,
  Rocket,
  Save,
  Trash2,
  Waypoints,
} from "lucide-react";
import { type FormEvent, useCallback, useEffect, useMemo, useState } from "react";
import type { Seed } from "@/components/agent/conversation";
import { canUseHelper } from "@/components/agent/helper";
import { ErrorFix } from "@/components/error-fix";
import { useFeedbackSettings } from "@/components/feedback/parts";
import { branchesOf, useRepo } from "@/components/git/shared";
import { Page, PageHeader } from "@/components/page";
import { ConfirmDialog } from "@/components/settings/kit";
import { NoAccess, PageSkeleton, QueryError } from "@/components/states";
import { StatusBadge } from "@/components/status-badge";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { UiKitAgent } from "@/components/ui-kit/agent-tab";
import { BindDialog, SlotBadge } from "@/components/ui-kit/bind-dialog";
import { takeAgentHandoff } from "@/components/ui-kit/create-dialog";
import { UiCodeEditor } from "@/components/ui-kit/editor-loader";
import {
  GetCodeDialog,
  HistoryPanel,
  PreviewLinkDialog,
  VariantsPanel,
} from "@/components/ui-kit/item-panels";
import { LocaleMatrix } from "@/components/ui-kit/locale-matrix";
import {
  FileTree,
  ModuleList,
  ProblemList,
  Segmented,
  SizeMeter,
  textFiles,
  useAppScheme,
  useCompile,
} from "@/components/ui-kit/parts";
import { PreviewPanel } from "@/components/ui-kit/preview-panel";
import { ApiError, invalidateOp, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import {
  BUDGET_KB,
  changes,
  type Files,
  fileTree,
  KIND_LABEL,
  type Kind,
  type Look,
  manifestOf,
  parseJson,
  patchManifest,
  SHOWN,
  type UiBinding,
  type UiItem,
  variantsOf,
} from "@/lib/ui-kit";
import type { Motion } from "@/lib/ui-kit-motion";
import { cn } from "@/lib/utils";

const TABS = ["code", "locales", "variants", "history"] as const;
const SIDE_KEY = "ket.uikit.side";
type Side = "preview" | "agent";
const loadSide = (): Side => {
  try {
    return localStorage.getItem(SIDE_KEY) === "agent" ? "agent" : "preview";
  } catch {
    return "preview";
  }
};
type Tab = (typeof TABS)[number];

interface EditorSearch {
  branch?: string;
  tab?: Tab;
}

export const Route = createFileRoute("/$org/$project/$env/ui-kit/$itemId")({
  validateSearch: (s: Record<string, unknown>): EditorSearch => ({
    branch: typeof s.branch === "string" && s.branch ? s.branch : undefined,
    tab: TABS.includes(s.tab as Tab) && s.tab !== "code" ? (s.tab as Tab) : undefined,
  }),
  head: () => ({ meta: [{ title: `${t("nav.ui_kit")} · Ket` }] }),
  component: ItemPage,
});

type FilesOut = {
  commit?: string;
  files?: { path?: string; encoding?: string; content?: string | null; sha?: string }[];
};
type CommitResult = {
  branch?: string;
  deploy_request_id?: string | null;
  item?: UiItem | null;
  forge?: Parameters<typeof toast.pullRequest>[0];
};

function ItemPage() {
  const { project } = Route.useRouteContext();
  const { itemId } = Route.useParams();
  const search = Route.useSearch();
  const item = useOpQuery<UiItem>("ui_kit.get", { project_id: project.id, item: itemId });
  const { repo } = useRepo();
  if (!can(project, "ui:read")) return <NoAccess />;
  if (item.error) return <QueryError error={item.error} retry={() => void item.refetch()} />;
  if (repo.error) return <QueryError error={repo.error} retry={() => void repo.refetch()} />;
  if (!item.data || !repo.data) return <PageSkeleton />;
  const branch = search.branch ?? repo.data.default_branch ?? "main";
  return (
    <Editor
      key={`${item.data.id}@${branch}`}
      item={item.data}
      branch={branch}
      tab={search.tab ?? "code"}
    />
  );
}

function Editor({ item, branch, tab }: { item: UiItem; branch: string; tab: Tab }) {
  const { org, project, env, me } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const go = Route.useNavigate();
  const api = useApi();
  const qc = useQueryClient();
  const scheme = useAppScheme();
  const { refs } = useRepo();
  const path = item.path ?? "";
  const kind = item.kind as Kind;
  const writable = can(project, "ui:write");

  const filesQ = useOpQuery<FilesOut>("ui_kit.files", {
    project_id: project.id,
    item: path,
    ref: branch,
  });
  const commit = filesQ.data?.commit;
  const loaded = useMemo(() => textFiles(filesQ.data?.files), [filesQ.data]);
  const base = loaded.text;
  // the working set: reset whenever the branch head moves (a save, another writer)
  const [work, setWork] = useState<{ at?: string; files: Files } | null>(null);
  const files = work && work.at === commit ? work.files : base;
  const setFiles = useCallback((f: Files) => setWork({ at: commit, files: f }), [commit]);
  const diff = useMemo(() => changes(base, files), [base, files]);
  const dirty = diff.length > 0;
  const manifest = manifestOf(files);

  const compile = useCompile(
    { item: path, ...(commit ? { ref: commit } : {}), files: diff },
    { delay: 600, enabled: !!commit },
  );
  const build = compile.data?.build;
  const diags = compile.data?.diagnostics ?? [];
  const jsonProblems = Object.keys(files)
    .filter((p) => p.endsWith(".json") && parseJson(files[p]) === null)
    .map((p) => ({ severity: "error", message: t("uikit.bad_json"), file: p, where: p }));
  const problems = [
    ...jsonProblems,
    ...diags.map((d) => ({
      severity: d.severity,
      message: d.message ?? d.code ?? "",
      file: d.file,
      line: d.line,
      where: d.file ? `${d.file}${d.line ? `:${d.line}` : ""}` : d.code,
    })),
  ];

  const envSettings = useFeedbackSettings(project.id, env.id);
  const look = (envSettings.data?.effective as { look?: Look } | undefined)?.look ?? null;
  const bindingsQ = useOpQuery<{ bindings?: UiBinding[] }>("ui_kit.bindings", {
    env_id: env.id,
    limit: 100,
  });
  const bindings = (bindingsQ.data?.bindings ?? []).filter((b) => b.item_id === item.id);
  const live = item.envs?.find((e) => e.env_id === env.id);

  const entry =
    (typeof manifest.entry === "string" && manifest.entry) ||
    (files["index.tsx"] !== undefined ? "index.tsx" : "index.html");
  const [open, setOpen] = useState<string | null>(null);
  const [reveal, setReveal] = useState<{ line: number } | null>(null);
  const openFile =
    open && (open in files || loaded.binary.includes(open))
      ? open
      : entry in files
        ? entry
        : (Object.keys(files).sort()[0] ?? "");
  const [bottom, setBottom] = useState<"problems" | "size">("problems");
  const [tree, setTree] = useState(true);
  const [dialog, setDialog] = useState<
    null | "bind" | "link" | "code" | "deploy" | "delete" | "duplicate" | "file"
  >(null);
  const [previewLocale, setPreviewLocale] = useState<string | undefined>();

  // "Create with agent" (the gallery): its prompt goes out once the files are loaded, with the site screenshot
  const helper = canUseHelper(project) && writable;
  const [handoff] = useState(() => takeAgentHandoff(item.id ?? ""));
  const [side, setSideState] = useState<Side>(() => (handoff ? "agent" : loadSide()));
  const setSide = useCallback((v: Side) => {
    setSideState(v);
    try {
      localStorage.setItem(SIDE_KEY, v);
    } catch {
      // blocked storage: the choice lasts for this page only
    }
  }, []);
  const focusAgent = useCallback(() => setSide("agent"), [setSide]);
  const seed: Seed | undefined =
    handoff && filesQ.data ? { text: handoff.prompt, send: true, n: 1 } : undefined;

  const save = useOpMutation<CommitResult>("ui_kit.update_files");
  const doSave = useCallback(async () => {
    if (!dirty || !writable || save.isPending) return;
    try {
      const res = await save.mutateAsync({
        project_id: project.id,
        item: path,
        branch,
        files: diff,
        ...(commit ? { parent: commit } : {}),
        message: t("uikit.save_message", { path }),
      });
      // a forge that takes no push to the branch opened a pull request instead: nothing is saved there yet
      if (toast.pullRequest(res.forge)) return;
      toast.success(t("uikit.saved", { branch }));
    } catch (err) {
      toast.error(err);
    }
  }, [dirty, writable, save, project.id, path, branch, diff, commit]);

  useEffect(() => {
    const on = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || e.altKey) return;
      const k = e.key.toLowerCase();
      if (k === "s") {
        e.preventDefault();
        void doSave();
      } else if (k === "b") {
        e.preventDefault();
        void compile.refetch();
      }
    };
    addEventListener("keydown", on);
    return () => removeEventListener("keydown", on);
  }, [doSave, compile]);

  const [deploying, setDeploying] = useState(false);
  async function deploy() {
    setDeploying(true);
    const envBranch = `env/${env.slug}`;
    try {
      let at: FilesOut = {};
      try {
        at = await api.op<FilesOut>("ui_kit.files", {
          project_id: project.id,
          item: path,
          ref: envBranch,
        });
      } catch (err) {
        if (!(err instanceof ApiError && err.status === 404)) throw err;
      }
      const envText = textFiles(at.files).text;
      const envSha = new Map((at.files ?? []).map((f) => [f.path, f.sha]));
      const ch = [
        ...changes(envText, base).filter((c) => !(c.delete && loaded.binary.includes(c.path))),
        // binary assets (base64 under 1 MiB) go over when their blob differs
        ...(filesQ.data?.files ?? [])
          .filter(
            (f) => f.encoding === "base64" && f.content != null && envSha.get(f.path) !== f.sha,
          )
          .map((f) => ({
            path: f.path ?? "",
            content: f.content ?? "",
            encoding: "base64" as const,
          })),
      ];
      setDialog(null);
      if (!ch.length) {
        toast.success(t("uikit.deploy_same", { env: env.name }));
        return;
      }
      const res = await api.op<CommitResult>("ui_kit.update_files", {
        project_id: project.id,
        item: path,
        branch: envBranch,
        files: ch,
        message: t("uikit.deploy_message", { path, branch }),
      });
      await invalidateOp(qc, "ui_kit.get");
      await invalidateOp(qc, "ui_kit.list");
      if (toast.pullRequest(res.forge)) return;
      if (res.deploy_request_id)
        toast.action(t("uikit.deploy_requested", { env: env.name }), t("repo.open_request"), () =>
          navigate({
            href: `/${org.slug}/${project.slug}/${env.slug}/deploy-requests/${res.deploy_request_id}`,
          }),
        );
      else toast.success(t("uikit.deployed", { env: env.name }));
    } catch (err) {
      toast.error(err);
    } finally {
      setDeploying(false);
    }
  }

  const del = useOpMutation<CommitResult>("ui_kit.delete");
  const setTab = (v: Tab) =>
    void go({ search: (s) => ({ ...s, tab: v === "code" ? undefined : v }) });

  const onMotion = (which: "enter" | "exit", m: Motion) => {
    const cur = (manifest.motion ?? {}) as Record<string, unknown>;
    setFiles({
      ...files,
      "ui.json": patchManifest(files["ui.json"], { motion: { ...cur, [which]: m } }),
    });
  };
  const variants = variantsOf(files);
  const branches = branchesOf(refs.data?.refs).map((r) =>
    (r.name ?? "").replace(/^refs\/heads\//, ""),
  );
  if (!branches.includes(branch)) branches.unshift(branch);

  if (filesQ.error) return <QueryError error={filesQ.error} retry={() => void filesQ.refetch()} />;

  const preview = (
    <PreviewPanel
      kind={kind}
      build={SHOWN.includes(kind) ? build : null}
      files={files}
      look={look}
      locale={previewLocale}
      image={handoff?.image}
      onMotion={writable ? onMotion : undefined}
      className="min-h-[32rem]"
    />
  );

  // a card the member accepted: the agent's files become unsaved changes (Undo restores the buffer)
  const acceptAgent = (next: Files) => {
    const before = files;
    setFiles(next);
    setSide("agent");
    toast.undo(
      t("helper.accepted", { n: changes(files, next).length }),
      () => setFiles(before),
      t("helper.accepted_body"),
    );
  };

  return (
    <Page>
      <PageHeader
        title={item.title || path}
        breadcrumb={[
          { label: t("nav.ui_kit"), href: `/${params.org}/${params.project}/${params.env}/ui-kit` },
          { label: item.title || path },
        ]}
        meta={
          <>
            <span>{t(KIND_LABEL[kind] ?? "uikit.k_component")}</span>
            <span className="font-mono">{path}</span>
            <StatusBadge
              tone={live ? "success" : "neutral"}
              label={t(live ? "uikit.live_in" : "uikit.not_in", { env: env.name })}
            />
            {bindings.map((b) => (
              <SlotBadge key={b.slot} slot={b.slot ?? ""} />
            ))}
            {dirty && (
              <span className="text-warning-foreground">
                {t("uikit.unsaved", { n: diff.length })}
              </span>
            )}
          </>
        }
        actions={
          <>
            <Select
              items={branches.map((b) => ({ value: b, label: b }))}
              value={branch}
              onValueChange={(b) => void go({ search: (s) => ({ ...s, branch: String(b) }) })}
            >
              <SelectTrigger
                size="sm"
                className="w-auto max-w-48 font-mono"
                aria-label={t("uikit.branch")}
              >
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {branches.map((b) => (
                  <SelectItem key={b} value={b}>
                    {b}
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            {can(project, "ui:deploy") && (SHOWN.includes(kind) || kind === "survey_kit") && (
              <Button variant="outline" onClick={() => setDialog("bind")}>
                <Waypoints aria-hidden />
                {t("uikit.bind")}
              </Button>
            )}
            {writable && (
              <Button
                variant="outline"
                disabled={dirty}
                title={dirty ? t("uikit.save_first") : undefined}
                loading={deploying}
                onClick={() => setDialog("deploy")}
              >
                <Rocket aria-hidden />
                {t("uikit.deploy")}
              </Button>
            )}
            {writable && (
              <Button disabled={!dirty} loading={save.isPending} onClick={() => void doSave()}>
                <Save aria-hidden />
                {t("common.save")}
              </Button>
            )}
          </>
        }
        overflow={[
          SHOWN.includes(kind) &&
            writable && {
              id: "preview",
              label: t("uikit.preview_on_site"),
              icon: <Link2 aria-hidden />,
              onSelect: () => setDialog("link"),
            },
          {
            id: "code",
            label: t("uikit.get_code"),
            icon: <Code2 aria-hidden />,
            onSelect: () => setDialog("code"),
          },
          writable && {
            id: "duplicate",
            label: t("uikit.duplicate"),
            icon: <CopyPlus aria-hidden />,
            onSelect: () => setDialog("duplicate"),
          },
          writable && {
            id: "delete",
            label: t("uikit.delete"),
            icon: <Trash2 aria-hidden />,
            destructive: true,
            confirm: "dialog",
            onSelect: () => setDialog("delete"),
          },
        ]}
      />
      <Tabs value={tab} onValueChange={(v) => setTab(v as Tab)}>
        <TabsList aria-label={t("uikit.views")}>
          <TabsTab value="code">{t("uikit.tab_code")}</TabsTab>
          <TabsTab value="locales">{t("uikit.locales")}</TabsTab>
          <TabsTab value="variants">{t("uikit.variants")}</TabsTab>
          <TabsTab value="history">{t("uikit.history")}</TabsTab>
        </TabsList>
      </Tabs>

      {tab === "code" && (
        // the preview sits beside the code only from 2xl: below that its toolbar and Monaco both need the full width
        <div
          className={cn(
            "grid min-w-0 overflow-hidden rounded-xl border bg-card",
            tree
              ? "md:grid-cols-[11rem_minmax(0,1fr)] 2xl:grid-cols-[11rem_minmax(0,1fr)_minmax(0,1fr)]"
              : "2xl:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]",
          )}
        >
          {tree && (
            <div className="flex max-h-56 min-h-0 flex-col overflow-auto border-b p-1 md:max-h-none md:border-e md:border-b-0">
              <div className="flex items-center justify-between px-2 py-1">
                <span className="font-medium text-meta text-muted-foreground">
                  {t("uikit.files")}
                </span>
                {writable && (
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("uikit.new_file")}
                    onClick={() => setDialog("file")}
                  >
                    <FilePlus2 aria-hidden />
                  </Button>
                )}
              </div>
              {filesQ.isPending ? (
                <Skeleton className="m-1 h-32" />
              ) : (
                <FileTree
                  nodes={fileTree([...Object.keys(files), ...loaded.binary])}
                  open={openFile}
                  changed={new Set(diff.map((c) => c.path))}
                  onOpen={setOpen}
                />
              )}
            </div>
          )}
          <div className="flex min-w-0 flex-col border-b 2xl:border-e 2xl:border-b-0">
            <div className="flex h-9 items-center gap-2 border-b px-2">
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t(tree ? "uikit.hide_files" : "uikit.show_files")}
                aria-pressed={tree}
                onClick={() => setTree((v) => !v)}
              >
                {tree ? <PanelLeftClose aria-hidden /> : <PanelLeftOpen aria-hidden />}
              </Button>
              <span className="min-w-0 flex-1 truncate font-mono text-meta">{openFile}</span>
              {compile.isFetching && (
                <span className="text-meta text-muted-foreground">{t("uikit.compiling")}</span>
              )}
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("uikit.compile")}
                title="⌘B"
                onClick={() => void compile.refetch()}
              >
                <Hammer aria-hidden />
              </Button>
              {writable && openFile && openFile !== "ui.json" && openFile in files && (
                <Button
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("uikit.delete_file", { path: openFile })}
                  onClick={() => {
                    const { [openFile]: _gone, ...rest } = files;
                    setFiles(rest);
                  }}
                >
                  <Trash2 aria-hidden />
                </Button>
              )}
            </div>
            <div className="h-[28rem] min-h-0 2xl:h-auto 2xl:flex-1">
              {openFile in files ? (
                <UiCodeEditor
                  root={`${path}@${branch}`}
                  path={openFile}
                  value={files[openFile] ?? ""}
                  files={files}
                  onChange={(v) => setFiles({ ...files, [openFile]: v })}
                  readOnly={!writable}
                  diagnostics={diags}
                  label={t("uikit.editor_label", { path: openFile })}
                  reveal={reveal}
                />
              ) : (
                <p className="p-4 text-meta text-muted-foreground">{t("uikit.binary_file")}</p>
              )}
            </div>
            <div className="flex max-h-52 min-h-28 flex-col border-t">
              <div className="flex h-10 items-center gap-3 border-b px-2 text-meta" role="tablist">
                {(["problems", "size"] as const).map((b) => (
                  <button
                    key={b}
                    type="button"
                    role="tab"
                    aria-selected={bottom === b}
                    onClick={() => setBottom(b)}
                    className={cn(
                      "font-medium",
                      bottom === b
                        ? "text-foreground"
                        : "text-muted-foreground hover:text-foreground",
                    )}
                  >
                    {b === "problems"
                      ? t("uikit.problems", { n: problems.length })
                      : t("uikit.size")}
                  </button>
                ))}
                <div className="ms-auto w-56 min-w-0">
                  <SizeMeter build={build} budgetKb={BUDGET_KB[kind]} />
                </div>
              </div>
              <div className="min-h-0 overflow-auto" role="tabpanel">
                {bottom === "problems" ? (
                  <ProblemList
                    items={problems}
                    empty={compile.data ? t("uikit.no_problems") : t("uikit.compiling")}
                    onOpen={(f, line) => {
                      setOpen(f);
                      if (line) setReveal({ line });
                    }}
                  />
                ) : (
                  <div className="p-3">
                    <ModuleList build={build} />
                  </div>
                )}
              </div>
            </div>
          </div>
          <div className={cn("flex min-w-0 flex-col 2xl:col-span-1", tree && "md:col-span-2")}>
            {helper && (
              <div className="flex h-9 shrink-0 items-center border-b px-2">
                <Segmented
                  label={t("uikit.side")}
                  value={side}
                  options={[
                    ["preview", t("uikit.side_preview")],
                    ["agent", t("uikit.side_agent")],
                  ]}
                  onChange={setSide}
                />
              </div>
            )}
            <div hidden={helper && side !== "preview"} className="min-h-0 flex-1">
              {preview}
            </div>
            {helper && (
              // mounted while hidden: a card answered earlier still lands in the buffer
              <div hidden={side !== "agent"} className="h-[44rem] min-h-0">
                <UiKitAgent
                  project={project}
                  env={env}
                  memberId={me.member.id}
                  itemId={item.id ?? ""}
                  path={path}
                  kind={kind}
                  branch={branch}
                  commit={commit}
                  base={base}
                  files={files}
                  entry={entry}
                  look={look}
                  problems={problems.map((pr) => `${pr.where ?? ""} ${pr.message}`.trim())}
                  siteImage={handoff?.image}
                  seed={seed}
                  onAccept={acceptAgent}
                  onFocusRequest={focusAgent}
                />
              </div>
            )}
          </div>
        </div>
      )}

      {tab === "locales" && filesQ.isPending && <Skeleton className="h-96 rounded-xl" />}
      {tab === "locales" && !filesQ.isPending && (
        <div className="grid min-w-0 gap-4 2xl:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
          <LocaleMatrix
            files={files}
            item={path}
            onChange={setFiles}
            onPreview={setPreviewLocale}
            readOnly={!writable}
          />
          <div className="min-w-0 overflow-hidden rounded-xl border bg-card">{preview}</div>
        </div>
      )}

      {tab === "variants" && (
        <VariantsPanel
          path={path}
          kind={kind}
          commit={commit}
          base={base}
          files={files}
          look={look}
          scheme={scheme}
          onAdd={
            writable
              ? (key) => setFiles({ ...files, [`variants/${key}/${entry}`]: files[entry] ?? "" })
              : undefined
          }
        />
      )}

      {tab === "history" && (
        <HistoryPanel
          path={path}
          kind={kind}
          branch={branch}
          scheme={scheme}
          onRestore={
            writable
              ? (f, sha) => {
                  setFiles(f);
                  setTab("code");
                  toast.success(t("uikit.restored", { sha: sha.slice(0, 7) }));
                }
              : undefined
          }
        />
      )}

      <BindDialog
        open={dialog === "bind"}
        onOpenChange={(o) => setDialog(o ? "bind" : null)}
        item={item}
        variants={variants}
        bindings={bindings}
      />
      <PreviewLinkDialog
        open={dialog === "link"}
        onOpenChange={(o) => setDialog(o ? "link" : null)}
        item={item}
        variants={variants}
      />
      <GetCodeDialog
        open={dialog === "code"}
        onOpenChange={(o) => setDialog(o ? "code" : null)}
        path={path}
        branch={branch}
        files={files}
      />
      <ConfirmDialog
        open={dialog === "deploy"}
        onOpenChange={(o) => setDialog(o ? "deploy" : null)}
        title={t("uikit.deploy_title", { env: env.name })}
        description={t("uikit.deploy_body", { path, branch, env: env.name })}
        confirmLabel={t("uikit.deploy")}
        destructive={false}
        pending={deploying}
        onConfirm={() => void deploy()}
      />
      <ConfirmDialog
        open={dialog === "delete"}
        onOpenChange={(o) => setDialog(o ? "delete" : null)}
        title={t("uikit.delete_title")}
        description={t("uikit.delete_body", { path, branch })}
        confirmLabel={t("uikit.delete")}
        pending={del.isPending}
        onConfirm={() =>
          del.mutate(
            { project_id: project.id, item: path, branch },
            {
              onSuccess: (res) => {
                if (toast.pullRequest(res.forge)) return setDialog(null);
                toast.success(t("uikit.deleted", { path }));
                void navigate({ to: "/$org/$project/$env/ui-kit", params });
              },
              onError: (err) => toast.error(err),
            },
          )
        }
      />
      <DuplicateDialog
        open={dialog === "duplicate"}
        onOpenChange={(o) => setDialog(o ? "duplicate" : null)}
        path={path}
        branch={branch}
      />
      <NewFileDialog
        open={dialog === "file"}
        onOpenChange={(o) => setDialog(o ? "file" : null)}
        files={files}
        onAdd={(p) => {
          setFiles({ ...files, [p]: "" });
          setOpen(p);
        }}
      />
    </Page>
  );
}

function DuplicateDialog({
  open,
  onOpenChange,
  path,
  branch,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  path: string;
  branch: string;
}) {
  const { project } = Route.useRouteContext();
  const params = Route.useParams();
  const navigate = useNavigate();
  const [name, setName] = useState("");
  const [error, setError] = useState<unknown>(null);
  const dup = useOpMutation<CommitResult>("ui_kit.duplicate");
  const valid = /^[a-z0-9][a-z0-9-]{0,62}$/.test(name);
  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!valid) return;
    setError(null);
    try {
      const res = await dup.mutateAsync({ project_id: project.id, item: path, name, branch });
      onOpenChange(false);
      if (toast.pullRequest(res.forge)) return;
      toast.success(t("uikit.created", { path: res.item?.path ?? name }));
      if (res.item?.id)
        void navigate({
          to: "/$org/$project/$env/ui-kit/$itemId",
          params: { ...params, itemId: res.item.id },
          search: { branch },
        });
    } catch (err) {
      setError(err);
    }
  }
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{t("uikit.duplicate")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-3">
            <Field>
              <FieldLabel>{t("uikit.name")}</FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value.toLowerCase())}
                autoFocus
              />
            </Field>
            <ErrorFix error={error} className="text-sm" />
          </DialogPanel>
          <DialogFooter>
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" disabled={!valid} loading={dup.isPending}>
              {t("uikit.duplicate")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function NewFileDialog({
  open,
  onOpenChange,
  files,
  onAdd,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  files: Files;
  onAdd: (path: string) => void;
}) {
  const [p, setP] = useState("");
  const clean = p.trim().replace(/^\/+/, "");
  const valid =
    !!clean && !clean.split("/").includes("..") && !(clean in files) && /\.[a-z0-9]+$/i.test(clean);
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            if (!valid) return;
            onAdd(clean);
            setP("");
            onOpenChange(false);
          }}
        >
          <DialogHeader>
            <DialogTitle>{t("uikit.new_file")}</DialogTitle>
          </DialogHeader>
          <DialogPanel>
            <Field>
              <FieldLabel>{t("uikit.file_path")}</FieldLabel>
              <Input
                className="font-mono"
                value={p}
                placeholder="components/Button.tsx"
                onChange={(e) => setP(e.target.value)}
                autoFocus
              />
            </Field>
          </DialogPanel>
          <DialogFooter>
            <Button type="button" variant="ghost" onClick={() => onOpenChange(false)}>
              {t("common.cancel")}
            </Button>
            <Button type="submit" disabled={!valid}>
              {t("uikit.add_file")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}
