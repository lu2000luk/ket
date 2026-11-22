// Script editor (08 §2.4, §2.5; 03 §21.4): Monaco with @ket/script-types and the project overlay, a file tree of
// `scripts/<slug>/` on the picked branch (`?branch=`, default `env/<env>`), Save = a commit to that branch,
// Deploy = a build plus `scripts.deploy` (a commit on `env/<env>`), and the test panel (fixture or replay).
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { FilePlus, GitBranch, Rocket, Save, Trash2 } from "lucide-react";
import { type FormEvent, useEffect, useMemo, useState } from "react";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { CodeEditor } from "@/components/scripts/editor-loader";
import { ChoiceField, useBase } from "@/components/scripts/parts";
import { TestPanel } from "@/components/scripts/test-panel";
import { useScript } from "@/components/scripts/use-script";
import { QueryError } from "@/components/states";
import { Alert, AlertDescription } from "@/components/ui/alert";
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
  /** false: the directory does not exist on this branch */
  exists: boolean;
}

/** The script directory's files at `ref`: one tree listing, then each blob by id. */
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
      return { files: {}, binary: [], exists: false };
    throw e;
  }
  const blobs = (tree.entries ?? []).filter((e) => e.type === "blob" && e.sha && e.path);
  const out: Loaded = { files: {}, binary: [], exists: true };
  await Promise.all(
    blobs.map(async (b) => {
      const blob = await api.op<Out<"git_blobs.get">>("git_blobs.get", {
        project_id: projectId,
        sha: b.sha,
      });
      const rel = (b.path ?? "").slice(dir.length + 1);
      if (blob.encoding === "base64") out.binary.push(rel);
      else out.files[rel] = blob.content ?? "";
    }),
  );
  return out;
}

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

  // a new branch or a reloaded tree starts a clean working copy; an empty dir starts from the template
  // (only on new files: a refetched script after a deploy must not drop unsaved edits)
  // biome-ignore lint/correctness/useExhaustiveDependencies: keyed on the loaded files only
  useEffect(() => {
    if (!loaded.data || !script.data) return;
    const empty = !loaded.data.exists || Object.keys(loaded.data.files).length === 0;
    setEdits(empty ? starterFiles(script.data.name ?? slug, script.data.runtime) : {});
    setDeleted([]);
    setDiagnostics([]);
  }, [loaded.data, !!script.data]);

  const files = useMemo(() => {
    const all: Record<string, string> = { ...(loaded.data?.files ?? {}), ...edits };
    for (const d of deleted) delete all[d];
    return all;
  }, [loaded.data, edits, deleted]);
  const paths = Object.keys(files).sort();
  const changed = paths.filter((p) => loaded.data?.files[p] !== files[p]);
  const removed = deleted.filter((p) => p in (loaded.data?.files ?? {}));
  const dirty = changed.length + removed.length > 0;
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
        ...(head ? { parent: head } : {}),
        files: [
          ...changed.map((p) => ({ path: `${dir}/${p}`, content: files[p] })),
          ...removed.map((p) => ({ path: `${dir}/${p}`, delete: true })),
        ],
      });
      setMessage("");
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
    if (!name) return;
    try {
      await api.op("git_branches.create", { project_id: project.id, name, from: branch });
      setNewBranch(null);
      await refs.refetch();
      void navigate({ to: ".", search: { branch: name } });
    } catch (err) {
      toast.error(err);
    }
  }

  function addFile(e: FormEvent) {
    e.preventDefault();
    const p = (newFile ?? "").trim().replace(/^\/+/, "");
    if (!p || p.includes("..")) return;
    setEdits((x) => ({ ...x, [p]: files[p] ?? "" }));
    setDeleted((d) => d.filter((x) => x !== p));
    setActive(p);
    setNewFile(null);
  }

  if (script.isError) return null;
  if (refs.isError) return <QueryError error={refs.error} retry={() => refs.refetch()} />;
  if (loaded.isError) return <QueryError error={loaded.error} retry={() => loaded.refetch()} />;

  const choices = Array.from(new Set([branch, envBranch(env.slug), ...branches])).map((b) => ({
    value: b,
    label: b,
  }));

  return (
    <div className="flex h-full flex-col gap-3 p-6 pt-3">
      <form className="flex flex-wrap items-end gap-3" onSubmit={save}>
        <ChoiceField
          className="w-56"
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
        <Field className="min-w-64 flex-1">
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
      {loaded.data && !loaded.data.exists && (
        <Alert>
          <AlertDescription>{t("editor.new_on_branch", { branch })}</AlertDescription>
        </Alert>
      )}
      <div className="grid min-h-[480px] flex-1 grid-cols-[14rem_minmax(0,1fr)_26rem] gap-3">
        <section
          aria-label={t("editor.files")}
          className="flex flex-col gap-2 rounded-lg border p-2"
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
                    className="flex-1 truncate rounded px-2 py-1 text-start font-mono text-xs outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring aria-[current=true]:bg-accent"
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
                      onClick={() => {
                        setDeleted((d) => [...d, p]);
                        setEdits(({ [p]: _, ...rest }) => rest);
                      }}
                    >
                      <Trash2 aria-hidden />
                    </Button>
                  )}
                </li>
              ))}
              {loaded.data.binary.map((p) => (
                <li key={p} className="px-2 py-1 font-mono text-muted-foreground text-xs">
                  {p} ({t("editor.binary")})
                </li>
              ))}
            </ul>
          )}
        </section>
        <section aria-label={t("editor.code")} className="flex min-h-0 flex-col gap-2">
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
          ) : (
            <Skeleton className="h-full w-full" />
          )}
          {diagnostics.length > 0 && (
            <ul aria-label={t("editor.diagnostics")} className="flex flex-col gap-1 text-xs">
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
                    className="text-start underline-offset-2 hover:underline"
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
        {script.data && <TestPanel script={script.data} build={build} lastBuild={lastBuild} />}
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
                />
                <FieldDescription>{t("editor.file_path_body", { dir })}</FieldDescription>
              </Field>
            </DialogPanel>
            <DialogFooter>
              <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
              <Button type="submit">{t("editor.add_file")}</Button>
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
                />
                <FieldDescription>{t("editor.branch_from", { branch })}</FieldDescription>
              </Field>
            </DialogPanel>
            <DialogFooter>
              <DialogClose render={<Button variant="outline" />}>{t("common.cancel")}</DialogClose>
              <Button type="submit">{t("editor.create_branch")}</Button>
            </DialogFooter>
          </form>
        </DialogPopup>
      </Dialog>
    </div>
  );
}
