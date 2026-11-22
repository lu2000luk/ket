// Script editor (08 §2.4, §2.5; 03 §21.4): Monaco with @ket/script-types and the project overlay, a file tree of
// `scripts/<slug>/` on the picked branch (`?branch=`, default `env/<env>`), Save = a commit to that branch,
// Deploy = a build plus `scripts.deploy` (a commit on `env/<env>`), and the test panel (fixture or replay).
import { keepPreviousData, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useBlocker, useNavigate } from "@tanstack/react-router";
import { FilePlus, GitBranch, Rocket, Save, Trash2 } from "lucide-react";
import { type FormEvent, useEffect, useMemo, useRef, useState } from "react";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { CodeEditor } from "@/components/scripts/editor-loader";
import { ChoiceField, useBase } from "@/components/scripts/parts";
import { TestPanel } from "@/components/scripts/test-panel";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
import {
  AlertDialog,
  AlertDialogClose,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogPopup,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogClose,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Skeleton } from "@/components/ui/skeleton";
import { type Api, ApiError, invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  buildVersion,
  type Diagnostic,
  envBranch,
  isEnvBranch,
  type Out,
  type ScriptVersion,
  scriptDir,
  shortSha,
  starterFiles,
} from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/")({
  validateSearch: (s: Record<string, unknown>): { branch?: string } =>
    typeof s.branch === "string" && s.branch ? { branch: s.branch } : {},
  component: EditorPage,
});

interface Loaded {
  /** path (relative to the script dir) → content; base64 files are kept out of the editor */
  files: Record<string, string>;
  binary: string[];
  /** text files over MAX_FILE, listed but not opened in the editor */
  large: string[];
  /** the tree listing hit the server's 10,000 entry cap */
  truncated: boolean;
  /** false: the directory does not exist on this branch */
  exists: boolean;
}

/** Files above this size are listed, not loaded into Monaco. */
const MAX_FILE = 1_000_000;
/** Parallel blob fetches: the API allows a burst of 100 per actor (08 §3). */
const CONCURRENCY = 8;

/** The script directory's files at `ref`: one tree listing, then each blob by id, 8 at a time. */
async function loadFiles(api: Api, projectId: string, ref: string, dir: string): Promise<Loaded> {
  let tree: Out<"git_trees.get">;
  try {
    tree = await api.op<Out<"git_trees.get">>("git_trees.get", {
      project_id: projectId,
      ref,
      path: dir,
      recursive: true,
    });
  } catch (e) {
    if (e instanceof ApiError && e.code === "not_found")
      return { files: {}, binary: [], large: [], truncated: false, exists: false };
    throw e;
  }
  const blobs = (tree.entries ?? []).filter((e) => e.type === "blob" && e.sha && e.path);
  const out: Loaded = {
    files: {},
    binary: [],
    large: [],
    truncated: !!tree.truncated,
    exists: true,
  };
  let next = 0;
  async function worker() {
    while (next < blobs.length) {
      const b = blobs[next++];
      const blob = await api.op<Out<"git_blobs.get">>("git_blobs.get", {
        project_id: projectId,
        sha: b.sha,
      });
      const rel = (b.path ?? "").slice(dir.length + 1);
      if (blob.encoding === "base64") out.binary.push(rel);
      else if ((blob.content ?? "").length > MAX_FILE) out.large.push(rel);
      else out.files[rel] = blob.content ?? "";
    }
  }
  await Promise.all(Array.from({ length: Math.min(CONCURRENCY, blobs.length) }, worker));
  out.binary.sort();
  out.large.sort();
  return out;
}

/** Why a new file path is not allowed (relative to the script dir), or null. */
function pathError(raw: string, existing: string[]): string | null {
  const p = raw.trim().replace(/^\/+/, "");
  if (!p) return null;
  if (/\s/.test(p) || p.split("/").some((s) => s === "" || s === "." || s === ".."))
    return t("editor.path_invalid");
  if (existing.some((f) => f === p || f.startsWith(`${p}/`) || p.startsWith(`${f}/`)))
    return t("editor.path_taken");
  return null;
}

/** Why a new branch name is not allowed, or null (`env/*` belongs to environments, git write.ex). */
const branchError = (name: string): string | null =>
  isEnvBranch(name) ? t("editor.branch_env") : null;

function EditorPage() {
  const { project, env } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = useNavigate();
  const base = useBase();
  const api = useApi();
  const qc = useQueryClient();
  const script = useScript();
  const slug = script.data?.slug ?? "";
  const dir = scriptDir(slug);
  const branch = search.branch ?? envBranch(env.slug);
  const writable = can(project, "scripts:write");

  const refs = useOpQuery<Out<"git_refs.list">>("git_refs.list", {
    project_id: project.id,
    prefix: "refs/heads/",
    limit: 200,
  });
  const branches = (refs.data?.refs ?? [])
    .map((r) => (r.name ?? "").replace(/^refs\/heads\//, ""))
    .filter(Boolean);
  const head = refs.data?.refs?.find((r) => r.name === `refs/heads/${branch}`)?.sha;

  const loaded = useQuery({
    queryKey: ["script-files", project.id, branch, dir, head ?? null],
    queryFn: () => loadFiles(api, project.id, branch, dir),
    enabled: !!slug && refs.isSuccess,
    staleTime: Number.POSITIVE_INFINITY,
    // a moved head refetches the files without blanking the tree and editor
    placeholderData: keepPreviousData,
  });
  const types = useOpQuery<Out<"script_types.generate">>("script_types.generate", {
    project_id: project.id,
    env_id: env.id,
  });

  // the working copy: edits over the loaded files, plus deletions
  const [edits, setEdits] = useState<Record<string, string>>({});
  const [deleted, setDeleted] = useState<string[]>([]);
  const [active, setActive] = useState<string | null>(null);
  const [diagnostics, setDiagnostics] = useState<Diagnostic[]>([]);
  const [lastBuild, setLastBuild] = useState<ScriptVersion | undefined>();
  const [saving, setSaving] = useState(false);
  const [deploying, setDeploying] = useState(false);
  const [newFile, setNewFile] = useState<string | null>(null);
  const [newBranch, setNewBranch] = useState<string | null>(null);
  const [message, setMessage] = useState("");
  const [creatingBranch, setCreatingBranch] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState<string | null>(null);
  /** the head the working copy is based on: Save sends it as `parent`, so a moved branch answers 409 */
  const [baseHead, setBaseHead] = useState<string | undefined>();
  const resetFor = useRef<string | null>(null);

  const files = useMemo(() => {
    const all: Record<string, string> = { ...(loaded.data?.files ?? {}), ...edits };
    for (const d of deleted) delete all[d];
    return all;
  }, [loaded.data, edits, deleted]);
  const paths = Object.keys(files).sort();
  const changed = paths.filter((p) => loaded.data?.files[p] !== files[p]);
  const removed = deleted.filter((p) => p in (loaded.data?.files ?? {}));
  const dirty = changed.length + removed.length > 0;

  // only a new branch or script starts a clean working copy (an empty dir starts from the template); a head that
  // moves under unsaved edits (a push, a teammate's save) keeps them and shows a notice instead
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed on the loaded files only
  useEffect(() => {
    if (!loaded.data || loaded.isPlaceholderData || !script.data) return;
    const key = `${branch}\n${dir}`;
    if (resetFor.current !== key) {
      resetFor.current = key;
      const empty = !loaded.data.exists || Object.keys(loaded.data.files).length === 0;
      setEdits(empty ? starterFiles(script.data.name ?? slug, script.data.runtime) : {});
      setDeleted([]);
      setDiagnostics([]);
      setBaseHead(head);
    } else if (!dirty) setBaseHead(head);
  }, [loaded.data, loaded.isPlaceholderData, !!script.data]);
  const moved = dirty && !!baseHead && !!head && head !== baseHead;

  // unsaved edits live in this component: confirm before a branch switch, a tab switch or leaving the page
  useBlocker({
    shouldBlockFn: () => dirty && !window.confirm(t("editor.leave_unsaved")),
    enableBeforeUnload: () => dirty,
  });
  const current =
    active && active in files ? active : (paths.find((p) => /^index\.[jt]s$/.test(p)) ?? paths[0]);

  async function build(): Promise<ScriptVersion> {
    const v = await buildVersion(
      api,
      project.id,
      script.data?.id ?? "",
      files,
      message || undefined,
    );
    setLastBuild(v);
    setDiagnostics((v.diagnostics ?? []) as Diagnostic[]);
    await invalidateOp(qc, "script_versions.list");
    return v;
  }

  async function save(e?: FormEvent) {
    e?.preventDefault();
    if (!dirty) return;
    setSaving(true);
    try {
      const res = await api.op<Out<"git_commits.create">>("git_commits.create", {
        project_id: project.id,
        branch,
        message: message || t("editor.default_message", { slug }),
        ...(baseHead ? { parent: baseHead } : {}),
        files: [
          ...changed.map((p) => ({ path: `${dir}/${p}`, content: files[p] })),
          ...removed.map((p) => ({ path: `${dir}/${p}`, delete: true })),
        ],
      });
      setMessage("");
      // drop what was just committed; edits typed while saving stay
      const saved = { ...files };
      setEdits((x) => Object.fromEntries(Object.entries(x).filter(([p, v]) => saved[p] !== v)));
      setDeleted((d) => d.filter((p) => !removed.includes(p)));
      setBaseHead(res.commit?.sha ?? undefined);
      toast.success(
        t("editor.saved", { branch, sha: shortSha(res.commit?.sha) }),
        (res.messages ?? []).join("\n") || undefined,
      );
      await refs.refetch();
      await invalidateOp(qc, "scripts.get");
      if (res.deploy_request_id)
        void navigate({ href: `${base}/deploy-requests/${res.deploy_request_id}` });
    } catch (err) {
      toast.error(err, t("editor.save_failed"));
    } finally {
      setSaving(false);
    }
  }

  async function createBranch(e: FormEvent) {
    e.preventDefault();
    const name = (newBranch ?? "").trim();
    if (!name || branchError(name) || creatingBranch) return;
    setCreatingBranch(true);
    try {
      await api.op("git_branches.create", { project_id: project.id, name, from: branch });
      setNewBranch(null);
      await refs.refetch();
      void navigate({ to: ".", search: { branch: name } });
    } catch (err) {
      toast.error(err);
    } finally {
      setCreatingBranch(false);
    }
  }

  function addFile(e: FormEvent) {
    e.preventDefault();
    const p = (newFile ?? "").trim().replace(/^\/+/, "");
    if (!p || pathError(p, paths)) return;
    setEdits((x) => ({ ...x, [p]: files[p] ?? "" }));
    setDeleted((d) => d.filter((x) => x !== p));
    setActive(p);
    setNewFile(null);
  }

  if (script.isError) return null;
  if (refs.isError) return <QueryError error={refs.error} retry={() => refs.refetch()} />;
  if (loaded.isError) return <QueryError error={loaded.error} retry={() => loaded.refetch()} />;

  const unknownBranch =
    refs.isSuccess && branch !== envBranch(env.slug) && !branches.includes(branch);
  const fileError = pathError(newFile ?? "", paths);
  const newBranchError = branchError((newBranch ?? "").trim());
  const choices = Array.from(new Set([branch, envBranch(env.slug), ...branches])).map((b) => ({
    value: b,
    label: b,
  }));

  return (
    <div className="flex h-full flex-col gap-3 p-6 pt-3">
      <form className="flex flex-wrap items-end gap-3" onSubmit={save}>
        <ChoiceField
          className="w-full sm:w-56"
          label={t("editor.branch")}
          value={branch}
          onChange={(b) => void navigate({ to: ".", search: { branch: b } })}
          choices={choices}
        />
        {writable && (
          <Button type="button" variant="outline" onClick={() => setNewBranch("")}>
            <GitBranch aria-hidden />
            {t("editor.new_branch")}
          </Button>
        )}
        <Field className="min-w-0 basis-64 flex-1">
          <FieldLabel>{t("editor.message")}</FieldLabel>
          <Input
            value={message}
            onChange={(e) => setMessage(e.target.value)}
            placeholder={t("editor.default_message", { slug })}
          />
        </Field>
        {writable && (
          <Button type="submit" variant="outline" disabled={!dirty} loading={saving}>
            <Save aria-hidden />
            {t("editor.save", { count: changed.length + removed.length })}
          </Button>
        )}
        {can(project, "scripts:deploy") && script.data && (
          <Button type="button" onClick={() => setDeploying(true)}>
            <Rocket aria-hidden />
            {t("editor.deploy")}
          </Button>
        )}
      </form>
      {isEnvBranch(branch) && (
        <Alert variant="info">
          <AlertDescription>{t("editor.env_branch_note", { branch })}</AlertDescription>
        </Alert>
      )}
      {unknownBranch && (
        <Alert variant="warning">
          <AlertDescription>{t("editor.unknown_branch", { branch })}</AlertDescription>
        </Alert>
      )}
      {moved && (
        <Alert variant="warning" role="status">
          <AlertDescription className="flex flex-wrap items-center gap-3">
            {t("editor.branch_moved", { branch })}
            <Button size="xs" variant="outline" onClick={() => setBaseHead(head)}>
              {t("editor.rebase")}
            </Button>
          </AlertDescription>
        </Alert>
      )}
      {loaded.data?.truncated && (
        <Alert variant="warning">
          <AlertDescription>{t("editor.tree_truncated")}</AlertDescription>
        </Alert>
      )}
      {(refs.data?.next ?? null) !== null && (
        <p className="text-muted-foreground text-xs">{t("editor.branches_truncated")}</p>
      )}
      {loaded.data && !loaded.data.exists && (
        <Alert>
          <AlertDescription>{t("editor.new_on_branch", { branch })}</AlertDescription>
        </Alert>
      )}
      <div className="grid min-h-[480px] flex-1 grid-cols-1 gap-3 lg:grid-cols-[14rem_minmax(0,1fr)] 2xl:grid-cols-[14rem_minmax(0,1fr)_26rem]">
        <section
          aria-label={t("editor.files")}
          className="flex max-h-64 min-w-0 flex-col gap-2 overflow-auto rounded-lg border p-2 lg:max-h-none"
        >
          <div className="flex items-center justify-between">
            <h2 className="font-medium text-sm">{t("editor.files")}</h2>
            {writable && (
              <Button
                size="icon-xs"
                variant="ghost"
                aria-label={t("editor.new_file")}
                onClick={() => setNewFile("")}
              >
                <FilePlus aria-hidden />
              </Button>
            )}
          </div>
          {!loaded.data ? (
            <Skeleton className="h-24 w-full" />
          ) : (
            <ul className="flex flex-col gap-0.5">
              {paths.map((p) => (
                <li key={p} className="group flex items-center gap-1">
                  <button
                    type="button"
                    aria-current={p === current ? "true" : undefined}
                    onClick={() => setActive(p)}
                    title={p}
                    className="min-w-0 flex-1 truncate rounded px-2 py-1 text-start font-mono text-xs outline-none transition-colors hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring aria-[current=true]:bg-accent"
                    style={{ paddingInlineStart: `${0.5 + (p.split("/").length - 1) * 0.75}rem` }}
                  >
                    {p}
                    {changed.includes(p) && (
                      <>
                        <span className="text-warning-foreground" aria-hidden>
                          {" "}
                          •
                        </span>
                        <span className="sr-only">{t("editor.modified")}</span>
                      </>
                    )}
                  </button>
                  {writable && (
                    <Button
                      size="icon-xs"
                      variant="ghost"
                      aria-label={t("editor.delete_file", { path: p })}
                      className="opacity-60 transition-opacity group-focus-within:opacity-100 group-hover:opacity-100"
                      onClick={() => setConfirmDelete(p)}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </li>
              ))}
              {loaded.data.binary.map((p) => (
                <li
                  key={p}
                  className="truncate px-2 py-1 font-mono text-muted-foreground text-xs"
                  title={p}
                >
                  {p} ({t("editor.binary")})
                </li>
              ))}
              {loaded.data.large.map((p) => (
                <li
                  key={p}
                  className="truncate px-2 py-1 font-mono text-muted-foreground text-xs"
                  title={p}
                >
                  {p} ({t("editor.too_large")})
                </li>
              ))}
              {paths.length + loaded.data.binary.length + loaded.data.large.length === 0 && (
                <li className="px-2 py-1 text-muted-foreground text-xs">{t("editor.no_files")}</li>
              )}
            </ul>
          )}
        </section>
        <section
          aria-label={t("editor.code")}
          className="flex min-h-[480px] min-w-0 flex-col gap-2"
        >
          {current !== undefined ? (
            <div className="min-h-0 flex-1 overflow-hidden rounded-lg border">
              <CodeEditor
                root={`${dir}@${branch}`}
                path={current}
                value={files[current] ?? ""}
                onChange={(v) => setEdits((x) => ({ ...x, [current]: v }))}
                onSave={() => void save()}
                readOnly={!writable}
                typesOverlay={types.data?.env_d_ts}
                diagnostics={diagnostics}
                label={t("editor.code_label", { path: current })}
              />
            </div>
          ) : loaded.data ? (
            <div className="flex flex-1 items-center justify-center rounded-lg border border-dashed p-6 text-center text-muted-foreground text-sm">
              {t("editor.no_file_open")}
            </div>
          ) : (
            <Skeleton className="h-full w-full" />
          )}
          {diagnostics.length > 0 && (
            <ul
              aria-label={t("editor.diagnostics")}
              className="flex max-h-40 flex-col gap-1 overflow-auto text-xs"
            >
              {diagnostics.map((d, i) => (
                <li
                  // biome-ignore lint/suspicious/noArrayIndexKey: diagnostics have no id
                  key={i}
                  className={
                    d.severity === "warning"
                      ? "text-warning-foreground"
                      : "text-destructive-foreground"
                  }
                >
                  <button
                    type="button"
                    className="break-all text-start underline-offset-2 hover:underline focus-visible:underline focus-visible:outline-none"
                    onClick={() => d.file && setActive(d.file)}
                  >
                    {d.file ?? ""}
                    {d.line ? `:${d.line}:${d.column ?? 1}` : ""} [{d.source}] {d.message}
                  </button>
                </li>
              ))}
            </ul>
          )}
          {lastBuild && (
            <p className="text-muted-foreground text-xs" role="status">
              {t("editor.last_build", {
                id: lastBuild.id ?? "",
                status: lastBuild.status ?? "",
                ms: lastBuild.build_ms ?? 0,
              })}
            </p>
          )}
        </section>
        {script.data && (
          <div className="min-w-0 lg:col-span-2 2xl:col-span-1">
            <TestPanel script={script.data} build={build} lastBuild={lastBuild} />
          </div>
        )}
      </div>

      {script.data && (
        <DeployDialog
          open={deploying}
          onOpenChange={setDeploying}
          script={script.data}
          version={build}
        />
      )}

      <Dialog open={newFile !== null} onOpenChange={(o) => !o && setNewFile(null)}>
        <DialogPopup>
          <form onSubmit={addFile}>
            <DialogHeader>
              <DialogTitle>{t("editor.new_file")}</DialogTitle>
            </DialogHeader>
            <DialogPanel>
              <Field>
                <FieldLabel>{t("editor.file_path")}</FieldLabel>
                <Input
                  value={newFile ?? ""}
                  onChange={(e) => setNewFile(e.target.value)}
                  placeholder="lib/util.ts"
                  required
                  aria-invalid={fileError ? true : undefined}
                />
                {fileError ? (
                  <p role="alert" className="text-destructive-foreground text-xs">
                    {fileError}
                  </p>
                ) : (
                  <FieldDescription>{t("editor.file_path_body", { dir })}</FieldDescription>
                )}
              </Field>
            </DialogPanel>
            <DialogFooter>
              <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
              <Button type="submit" disabled={!!fileError}>
                {t("editor.add_file")}
              </Button>
            </DialogFooter>
          </form>
        </DialogPopup>
      </Dialog>

      <Dialog open={newBranch !== null} onOpenChange={(o) => !o && setNewBranch(null)}>
        <DialogPopup>
          <form onSubmit={createBranch}>
            <DialogHeader>
              <DialogTitle>{t("editor.new_branch")}</DialogTitle>
            </DialogHeader>
            <DialogPanel>
              <Field>
                <FieldLabel>{t("editor.branch_name")}</FieldLabel>
                <Input
                  value={newBranch ?? ""}
                  onChange={(e) => setNewBranch(e.target.value)}
                  placeholder="feature/better-scoring"
                  required
                  aria-invalid={newBranchError ? true : undefined}
                />
                {newBranchError ? (
                  <p role="alert" className="text-destructive-foreground text-xs">
                    {newBranchError}
                  </p>
                ) : (
                  <FieldDescription>{t("editor.branch_from", { branch })}</FieldDescription>
                )}
              </Field>
            </DialogPanel>
            <DialogFooter>
              <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
              <Button type="submit" disabled={!!newBranchError} loading={creatingBranch}>
                {t("editor.create_branch")}
              </Button>
            </DialogFooter>
          </form>
        </DialogPopup>
      </Dialog>

      <AlertDialog open={confirmDelete !== null} onOpenChange={(o) => !o && setConfirmDelete(null)}>
        <AlertDialogPopup>
          <AlertDialogHeader>
            <AlertDialogTitle className="break-all">
              {t("editor.delete_file", { path: confirmDelete ?? "" })}
            </AlertDialogTitle>
            <AlertDialogDescription>
              {t("editor.delete_file_body", { branch })}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogClose render={<Button variant="outline" />}>
              {t("common.cancel")}
            </AlertDialogClose>
            <Button
              variant="destructive"
              onClick={() => {
                const p = confirmDelete;
                if (p === null) return;
                setDeleted((d) => [...d, p]);
                setEdits(({ [p]: _, ...rest }) => rest);
                setConfirmDelete(null);
              }}
            >
              {t("editor.delete")}
            </Button>
          </AlertDialogFooter>
        </AlertDialogPopup>
      </AlertDialog>
    </div>
  );
}
