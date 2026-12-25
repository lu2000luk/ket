// Script editor (08 §2.4, §2.5; 03 §21.4): Monaco with @ket/script-types and the project overlay, a file tree of
// `scripts/<slug>/` on the picked branch (`?branch=`, default `env/<env>`), Save = a commit to that branch,
// Deploy = a build plus `scripts.deploy` (a commit on `env/<env>`), and beside the code the test panel (fixture or
// replay) or the agent helper (08 §13): it proposes changes as versions whose diff against the buffer the member
// accepts into the editor, and tests them before any deploy.
import { keepPreviousData, useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useBlocker, useNavigate } from "@tanstack/react-router";
import {
  CircleAlert,
  FileCode2,
  FilePlus,
  FlaskConical,
  GitBranch,
  Info,
  Rocket,
  Save,
  Sparkles,
  Split,
  Trash2,
  TriangleAlert,
} from "lucide-react";
import {
  type FormEvent,
  lazy,
  Suspense,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { AgentHelper, canUseHelper } from "@/components/agent/helper";
import { UnifiedDiff } from "@/components/agent/parts";
import type { AgentWorkspace, HelperSuggestion } from "@/components/agent/workspace";
import { useForgeBranch, useForgeLinks } from "@/components/forges/source-banner";
import { DeployDialog } from "@/components/scripts/deploy-dialog";
import { CodeEditor } from "@/components/scripts/editor-loader";
import { ExternalForm, useScriptSources } from "@/components/scripts/external-form";
import { useBase } from "@/components/scripts/parts";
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
import { Kbd } from "@/components/ui/kbd";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTab } from "@/components/ui/tabs";
import { Tip } from "@/components/ui/tooltip";
import {
  type AgentEvent,
  acceptedFiles,
  type ProposalView,
  textFiles,
  VERSION_CREATE,
} from "@/lib/agent";
import { type Api, ApiError, invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { filesDiff } from "@/lib/diff";
import { formatNumber, t } from "@/lib/i18n";
import {
  branchRoutes,
  buildVersion,
  type Diagnostic,
  EXTERNAL_FILE,
  envBranch,
  hookExample,
  isEnvBranch,
  languageOf,
  type Out,
  parseExternal,
  parseHookId,
  type ScriptVersion,
  scriptDir,
  shortSha,
  starterFiles,
} from "@/lib/scripts";
import { can } from "@/lib/session";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

// the repository's commit dialog: only a refused save needs it here
const CommitDialog = lazy(() =>
  import("@/components/git/edit").then((m) => ({ default: m.CommitDialog })),
);

export const Route = createFileRoute("/$org/$project/$env/scripts/$scriptId/")({
  // `deploy` opens the deploy dialog (the invocations page's "Deploy" empty-state action); `hook` starts an empty
  // script from that hook's handler (the hooks page's "New script for this hook")
  validateSearch: (
    s: Record<string, unknown>,
  ): { branch?: string; deploy?: true; hook?: string } => ({
    ...(typeof s.branch === "string" && s.branch ? { branch: s.branch } : {}),
    ...(s.deploy === true || s.deploy === "true" ? { deploy: true as const } : {}),
    ...(typeof s.hook === "string" && s.hook ? { hook: s.hook } : {}),
  }),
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

const SIDE_KEY = "ket.editor.side";
type Side = "tests" | "agent";
function loadSide(): Side {
  try {
    return localStorage.getItem(SIDE_KEY) === "agent" ? "agent" : "tests";
  } catch {
    return "tests";
  }
}

/** A proposed version against the editor buffer: per file, its hunks (08 §13 "proposes diffs"). */
function BufferDiff({ base, proposal }: { base: Record<string, string>; proposal: ProposalView }) {
  const next = textFiles(proposal.input.files) ?? {};
  if (proposal.status === "applied")
    return (
      <p className="text-meta text-success-foreground">
        {t("helper.accepted_note", { n: Object.keys(next).length })}
      </p>
    );
  const diffs = filesDiff(base, next);
  if (diffs.length === 0)
    return <p className="text-meta text-muted-foreground">{t("helper.no_changes")}</p>;
  return (
    <div className="flex min-w-0 flex-col gap-3">
      <p className="text-meta text-muted-foreground">{t("helper.diff_against_buffer")}</p>
      {diffs.map((d) => (
        <div key={d.path} className="flex min-w-0 flex-col gap-1.5">
          <div className="flex min-w-0 items-center gap-2 text-meta">
            <FileCode2 aria-hidden className="size-3 shrink-0 text-muted-foreground" />
            <span className="min-w-0 truncate font-mono text-mono" title={d.path}>
              {d.path}
            </span>
            {d.status !== "changed" && (
              <span className="text-muted-foreground">
                {t(d.status === "added" ? "helper.file_added" : "helper.file_deleted")}
              </span>
            )}
            <span className="ms-auto shrink-0 tabular-nums">
              <span className="text-success-foreground">+{d.added}</span>{" "}
              <span className="text-destructive-foreground">−{d.removed}</span>
            </span>
          </div>
          <UnifiedDiff diff={d.unified} className="max-h-48" />
        </div>
      ))}
    </div>
  );
}

function EditorPage() {
  const { project, env, me } = Route.useRouteContext();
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
  // a free branch only runs where a branch flag routes it (R-15): preview which flags of this env do
  const free = !isEnvBranch(branch);
  const [lastBuild, setLastBuild] = useState<ScriptVersion | undefined>();
  const lastBuildId = lastBuild?.status === "ready" ? lastBuild.id : undefined;
  const flags = useOpQuery<Out<"flags.list">>(
    "flags.list",
    { env_id: env.id, limit: 200 },
    { enabled: free && can(project, "flags:read") },
  );
  const routes = free && slug ? branchRoutes(flags.data?.flags ?? [], slug, branch) : [];
  // the npm types of the newest build (its deps lock is what the next build reuses)
  const latest = useOpQuery<Out<"script_versions.list">>(
    "script_versions.list",
    { project_id: project.id, script_id: script.data?.id ?? "", status: "ready", limit: 1 },
    { enabled: !!script.data?.id && !lastBuildId },
  );
  const typedVersion = lastBuildId ?? latest.data?.versions?.[0]?.id;
  const npmTypes = useOpQuery<Out<"script_versions.npm_types">>(
    "script_versions.npm_types",
    { project_id: project.id, id: typedVersion ?? "" },
    { enabled: !!typedVersion, staleTime: Number.POSITIVE_INFINITY },
  );
  const types = useOpQuery<Out<"script_types.generate">>("script_types.generate", {
    project_id: project.id,
    env_id: env.id,
  });
  const catalog = useOpQuery<Out<"scripts.hooks_catalog">>(
    "scripts.hooks_catalog",
    { project_id: project.id },
    { enabled: !!search.hook, staleTime: Number.POSITIVE_INFINITY },
  );
  const hookCode = useMemo(() => {
    if (!search.hook) return undefined;
    const p = parseHookId(search.hook);
    const family = catalog.data?.hooks.find((h) => h.id === p.family);
    return family && hookExample(family, p.key, p.background);
  }, [search.hook, catalog.data]);
  // a script made for one hook waits for the catalog (or its failure) before it picks the template
  const starterReady = !search.hook || !!catalog.data || catalog.isError;

  // the working copy: edits over the loaded files, plus deletions
  const [edits, setEdits] = useState<Record<string, string>>({});
  const [deleted, setDeleted] = useState<string[]>([]);
  const [active, setActive] = useState<string | null>(null);
  const [diagnostics, setDiagnostics] = useState<Diagnostic[]>([]);
  const [saving, setSaving] = useState(false);
  const [deploying, setDeployingState] = useState(!!search.deploy);
  const setDeploying = (open: boolean) => {
    setDeployingState(open);
    if (!open && search.deploy)
      void navigate({ to: ".", replace: true, search: { ...search, deploy: undefined } as never });
  };
  const [newFile, setNewFile] = useState<string | null>(null);
  const [newBranch, setNewBranch] = useState<string | null>(null);
  const [message, setMessage] = useState("");
  const [creatingBranch, setCreatingBranch] = useState(false);
  /** the head the working copy is based on: Save sends it as `parent`, so a moved branch answers 409 */
  const [baseHead, setBaseHead] = useState<string | undefined>();
  // why the last save was refused: the commit dialog opens on it
  const [failure, setFailure] = useState<ApiError | null>(null);
  const links = useForgeLinks();
  const onForge = useForgeBranch(branch);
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
    if (!loaded.data || loaded.isPlaceholderData || !script.data || !starterReady) return;
    const key = `${branch}\n${dir}`;
    if (resetFor.current !== key) {
      resetFor.current = key;
      const empty = !loaded.data.exists || Object.keys(loaded.data.files).length === 0;
      setEdits(empty ? starterFiles(script.data.name ?? slug, script.data.runtime, hookCode) : {});
      setDeleted([]);
      setDiagnostics([]);
      setBaseHead(head);
    } else if (!dirty) setBaseHead(head);
  }, [loaded.data, loaded.isPlaceholderData, !!script.data, starterReady]);
  const moved = dirty && !!baseHead && !!head && head !== baseHead;

  // unsaved edits live in this component: confirm before a branch switch, a tab switch or leaving the page
  useBlocker({
    shouldBlockFn: () => dirty && !window.confirm(t("editor.leave_unsaved")),
    enableBeforeUnload: () => dirty,
  });
  const current =
    active && active in files ? active : (paths.find((p) => /^index\.[jt]s$/.test(p)) ?? paths[0]);

  // a script another tool runs has one file: a form over it, or the file itself (12 §5.1)
  const external = script.data?.runtime === "external";
  const [view, setView] = useState<"form" | "json">("form");
  const form = external && view === "form" && EXTERNAL_FILE in files;
  // no file list beside the form, also while the form's file loads
  const alone = external && view === "form" && (!loaded.data || form);
  const manifest = external ? parseExternal(files[EXTERNAL_FILE] ?? "") : null;
  const sources = useScriptSources(external);

  // the column beside the code: Tests or the agent helper (remembered per viewer)
  const [side, setSideState] = useState<Side>(loadSide);
  const setSide = (v: Side) => {
    setSideState(v);
    try {
      localStorage.setItem(SIDE_KEY, v);
    } catch {
      // blocked storage: the choice lasts for this page only
    }
  };
  // biome-ignore lint/correctness/useExhaustiveDependencies: setSide only sets state and storage
  const focusHelper = useCallback(() => setSide("agent"), []);

  // a card the member approved is the accepted diff: a version's complete files, so they replace the buffer and
  // paths it leaves out are deleted (Save commits them); Undo restores the buffer, edits typed since included
  function onAgentEvents(fresh: AgentEvent[], all: AgentEvent[]) {
    for (const e of fresh) {
      if (e.type !== "proposal.resolved" || e.payload.status !== "applied") continue;
      const next = acceptedFiles(all, String(e.payload.proposal_id ?? ""));
      if (!next) continue;
      const before = { edits, deleted };
      setEdits((x) => ({ ...x, ...next }));
      setDeleted((d) => [...new Set([...d, ...paths])].filter((p) => !(p in next)));
      toast.undo(
        t("helper.accepted", { n: Object.keys(next).length }),
        () => {
          setEdits(before.edits);
          setDeleted(before.deleted);
        },
        t("helper.accepted_body"),
      );
    }
  }

  const workspace: AgentWorkspace = {
    kind: "script",
    label: t("helper.files_attached", { n: paths.length }),
    snapshot: () => ({
      kind: "script",
      script_id: script.data?.id ?? "",
      slug,
      branch,
      entry: paths.find((p) => /^index\.[jt]s$/.test(p)) ?? "index.ts",
      files,
    }),
    preview: (p) =>
      p.op === VERSION_CREATE && textFiles(p.input.files) ? (
        <BufferDiff base={files} proposal={p} />
      ) : null,
    approveLabel: (p) => (p.op === VERSION_CREATE ? t("helper.accept_into_editor") : undefined),
  };
  const suggestions: HelperSuggestion[] = [
    {
      label: t("helper.script_suggest_review"),
      text: t("helper.script_suggest_review"),
      send: true,
    },
    {
      label: t("helper.script_suggest_test"),
      text: t("helper.script_suggest_test"),
      send: true,
    },
    { label: t("helper.script_suggest_change"), text: t("helper.script_suggest_change_seed") },
  ];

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

  const commitFiles = () => [
    ...changed.map((p) => ({ path: `${dir}/${p}`, content: files[p] })),
    ...removed.map((p) => ({ path: `${dir}/${p}`, delete: true })),
  ];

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
        files: commitFiles(),
      });
      setMessage("");
      // the branch did not move: the edits and the head they started from stay
      if (toast.pullRequest(res.forge)) return;
      const url = links.commit(res.forge?.sha);
      const said = t("editor.saved", { branch, sha: shortSha(res.commit?.sha) });
      if (url)
        toast.action(said, t("forge.commit_link"), () => window.open(url, "_blank", "noopener"));
      else toast.success(said, (res.messages ?? []).join("\n") || undefined);
      await committed(res);
      if (res.deploy_request_id)
        void navigate({ href: `${base}/deploy-requests/${res.deploy_request_id}` });
    } catch (err) {
      // the branch moved, or its forge refused it: the dialog has the ways out
      if (err instanceof ApiError && err.status === 409 && err.details?.reason) setFailure(err);
      else toast.error(err, t("editor.save_failed"));
    } finally {
      setSaving(false);
    }
  }

  /** What was just committed to this branch is no edit any more; edits typed while saving stay. */
  async function committed(res: Out<"git_commits.create">) {
    const now = { ...files };
    // the new head's files are what was just committed: seed them so the editor never falls back to the old head
    if (res.commit?.sha && loaded.data)
      qc.setQueryData(["script-files", project.id, branch, dir, res.commit.sha], {
        ...loaded.data,
        exists: true,
        files: now,
      });
    setEdits((x) => Object.fromEntries(Object.entries(x).filter(([p, v]) => now[p] !== v)));
    setDeleted((d) => d.filter((p) => !removed.includes(p)));
    setBaseHead(res.commit?.sha ?? undefined);
    await refs.refetch();
    await invalidateOp(qc, "scripts.get");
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

  // a deletion only changes the working copy until Save: reversible, so an Undo toast instead of a confirmation
  function deleteFile(p: string) {
    const content = files[p];
    const wasEdited = p in edits;
    setDeleted((d) => [...d, p]);
    setEdits(({ [p]: _, ...rest }) => rest);
    toast.undo(
      t("editor.file_deleted", { path: p }),
      () => {
        setDeleted((d) => d.filter((x) => x !== p));
        if (wasEdited) setEdits((x) => ({ ...x, [p]: content }));
      },
      t("editor.delete_file_body", { branch }),
    );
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
  if (refs.isError)
    return <QueryError error={refs.error} retry={() => refs.refetch()} className="" />;
  if (loaded.isError)
    return <QueryError error={loaded.error} retry={() => loaded.refetch()} className="" />;

  const unknownBranch =
    refs.isSuccess && branch !== envBranch(env.slug) && !branches.includes(branch);
  const fileError = pathError(newFile ?? "", paths);
  const newBranchError = branchError((newBranch ?? "").trim());
  const choices = Array.from(new Set([branch, envBranch(env.slug), ...branches]));
  const pending = changed.length + removed.length;
  const errors = diagnostics.filter((d) => d.severity !== "warning").length;
  const helper = canUseHelper(project);

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-3">
      {failure && (
        <Suspense>
          <CommitDialog
            refName={branch}
            base={baseHead}
            changes={commitFiles()}
            defaultMessage={t("editor.default_message", { slug })}
            message={message}
            failure={failure}
            onClose={() => setFailure(null)}
            onDone={(to, res) => {
              setFailure(null);
              setMessage("");
              if (to === branch) return void committed(res);
              // the edits went to the other branch: go there with them saved
              setEdits({});
              setDeleted([]);
              void refs.refetch();
              void navigate({ to: ".", search: { branch: to }, ignoreBlocker: true });
            }}
          />
        </Suspense>
      )}
      <form className="flex min-w-0 flex-wrap items-center gap-2" onSubmit={save}>
        <Select
          items={choices.map((b) => ({ value: b, label: b }))}
          value={branch}
          onValueChange={(b) => b && void navigate({ to: ".", search: { branch: String(b) } })}
        >
          <SelectTrigger
            size="sm"
            aria-label={t("editor.branch")}
            className="w-auto min-w-44 max-w-72 font-mono"
          >
            <GitBranch aria-hidden className="size-3.5 text-muted-foreground" />
            <SelectValue />
          </SelectTrigger>
          <SelectPopup>
            {choices.map((b) => (
              <SelectItem key={b} value={b} className="font-mono">
                {b}
              </SelectItem>
            ))}
          </SelectPopup>
        </Select>
        {writable && (
          <Button type="button" size="sm" variant="ghost" onClick={() => setNewBranch("")}>
            {t("editor.new_branch")}
          </Button>
        )}
        {isEnvBranch(branch) && (
          <Tip label={t("editor.env_branch_note", { branch })}>
            <span className="flex min-w-0 items-center gap-1.5 text-meta text-muted-foreground">
              <Info aria-hidden className="size-3.5 shrink-0" />
              <span className="min-w-0">{t("editor.env_branch_short", { env: env.name })}</span>
              <span className="sr-only">{t("editor.env_branch_note", { branch })}</span>
            </span>
          </Tip>
        )}
        {free && flags.isSuccess && (
          // basis-0: a long note truncates on the branch row instead of pushing Save and Deploy to a new line
          <span
            className="flex min-w-40 flex-1 basis-0 items-center gap-1.5 text-meta text-muted-foreground"
            data-testid="branch-routing"
            title={
              routes.length === 0
                ? t("editor.not_routed", { env: env.name })
                : `${t("editor.routed_by", { env: env.name })} ${routes
                    .map((r) => `${r.key} (${r.variants.join(", ")})`)
                    .join(", ")}`
            }
          >
            <Split aria-hidden className="size-3.5 shrink-0" />
            {routes.length === 0 ? (
              <span className="min-w-0 truncate">
                {t("editor.not_routed", { env: env.name })}{" "}
                <Link
                  to={`${base}/flags` as "/"}
                  className="text-foreground underline-offset-2 hover:underline"
                >
                  {t("editor.branch_flags")}
                </Link>
              </span>
            ) : (
              <span className="min-w-0 truncate">
                {t("editor.routed_by", { env: env.name })}{" "}
                {routes.map((r, i) => (
                  <span key={r.key}>
                    {i > 0 && ", "}
                    <Link
                      to={`${base}/flags/${encodeURIComponent(r.key)}` as "/"}
                      className="font-mono text-foreground underline-offset-2 hover:underline"
                    >
                      {r.key}
                    </Link>
                    <span className="text-gray-600">
                      {" "}
                      ({r.variants.join(", ")}
                      {r.enabled ? "" : `, ${t("editor.flag_off")}`})
                    </span>
                  </span>
                ))}
              </span>
            )}
          </span>
        )}
        <div className="ms-auto flex min-w-0 flex-wrap items-center gap-2">
          {writable && (
            <>
              <Input
                size="sm"
                aria-label={t("editor.message")}
                className="w-full sm:w-64"
                value={message}
                onChange={(e) => setMessage(e.target.value)}
                placeholder={t("editor.default_message", { slug })}
              />
              <Button
                type="submit"
                size="sm"
                variant="outline"
                disabled={!dirty}
                // its label changes once the branch's rules on the forge are known
                className={onForge.source ? "min-w-40" : undefined}
                loading={saving}
                tooltip={t("editor.save_hint")}
                shortcut="save"
              >
                <Save aria-hidden />
                {onForge.protected && onForge.source?.protected === "pull_request"
                  ? t("forge.open_pr")
                  : t("editor.save", { count: pending })}
              </Button>
            </>
          )}
          {can(project, "scripts:deploy") && script.data && (
            <Button type="button" size="sm" onClick={() => setDeploying(true)}>
              <Rocket aria-hidden />
              {t("editor.deploy")}
            </Button>
          )}
        </div>
      </form>
      {unknownBranch && (
        <Alert variant="warning">
          <TriangleAlert aria-hidden />
          <AlertDescription>{t("editor.unknown_branch", { branch })}</AlertDescription>
        </Alert>
      )}
      {moved && (
        <Alert variant="warning" role="status">
          <TriangleAlert aria-hidden />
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
          <TriangleAlert aria-hidden />
          <AlertDescription>{t("editor.tree_truncated")}</AlertDescription>
        </Alert>
      )}
      {loaded.data && !loaded.data.exists && (
        <Alert variant="info">
          <Info aria-hidden />
          <AlertDescription>{t("editor.new_on_branch", { branch })}</AlertDescription>
        </Alert>
      )}
      <div className="grid min-w-0 grid-cols-1 content-start gap-4 xl:flex-1 xl:grid-cols-[minmax(0,1fr)_24rem]">
        <div
          className={cn(
            "grid min-h-[560px] min-w-0 grid-cols-1 overflow-hidden rounded-xl border bg-card lg:h-[min(calc(100dvh-17rem),46rem)] xl:h-[calc(100dvh-17rem)]",
            !alone && "lg:grid-cols-[13rem_minmax(0,1fr)]",
            script.isPending && "invisible",
          )}
        >
          <section
            aria-label={t("editor.files")}
            hidden={alone}
            className="flex max-h-56 min-w-0 flex-col border-b bg-muted lg:max-h-none lg:border-e lg:border-b-0 [&[hidden]]:hidden"
          >
            <div className="flex h-9 shrink-0 items-center justify-between border-b ps-3 pe-1.5">
              <h2 className="font-medium text-micro text-muted-foreground uppercase tracking-wide">
                {t("editor.files")}
              </h2>
              {writable && !external && (
                <Button
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("editor.new_file")}
                  title={t("editor.new_file")}
                  onClick={() => setNewFile("")}
                >
                  <FilePlus aria-hidden />
                </Button>
              )}
            </div>
            {!loaded.data ? (
              <div className="flex flex-col gap-2 p-3" aria-busy="true">
                <Skeleton className="h-3.5 w-3/4" />
                <Skeleton className="h-3.5 w-1/2" />
                <Skeleton className="h-3.5 w-2/3" />
              </div>
            ) : (
              <ul className="flex min-h-0 flex-1 flex-col overflow-auto p-1.5">
                {paths.map((p) => {
                  const depth = p.split("/").length - 1;
                  const name = p.split("/").at(-1);
                  return (
                    <li key={p} className="group relative flex items-center">
                      <button
                        type="button"
                        aria-current={p === current ? "true" : undefined}
                        onClick={() => setActive(p)}
                        title={p}
                        className="flex h-7 min-w-0 flex-1 items-center gap-1.5 rounded-md pe-7 text-start font-mono text-mono text-muted-foreground outline-none hover:bg-gray-300 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring aria-[current=true]:bg-gray-400 aria-[current=true]:text-foreground"
                        style={{ paddingInlineStart: `${0.5 + depth * 0.75}rem` }}
                      >
                        <FileCode2 aria-hidden className="size-3.5 shrink-0 opacity-70" />
                        <span className="truncate">
                          {depth > 0 && (
                            <span className="text-gray-600">
                              {p.slice(0, -(name?.length ?? 0))}
                            </span>
                          )}
                          {name}
                        </span>
                        {changed.includes(p) && (
                          <>
                            <span
                              aria-hidden
                              className="ms-auto size-1.5 shrink-0 rounded-full bg-warning"
                            />
                            <span className="sr-only">{t("editor.modified")}</span>
                          </>
                        )}
                      </button>
                      {writable && p !== EXTERNAL_FILE && (
                        <Button
                          size="icon-xs"
                          variant="ghost"
                          aria-label={t("editor.delete_file", { path: p })}
                          title={t("editor.delete_file", { path: p })}
                          className="absolute end-0.5 opacity-0 focus-visible:opacity-100 group-hover:opacity-100"
                          onClick={() => deleteFile(p)}
                        >
                          <Trash2 aria-hidden />
                        </Button>
                      )}
                    </li>
                  );
                })}
                {[...loaded.data.binary, ...loaded.data.large].map((p) => (
                  <li
                    key={p}
                    className="flex h-7 items-center gap-1.5 truncate px-2 font-mono text-gray-600 text-mono"
                    title={p}
                  >
                    <span className="truncate">{p}</span>
                    <span className="shrink-0 text-micro">
                      {loaded.data?.binary.includes(p) ? t("editor.binary") : t("editor.too_large")}
                    </span>
                  </li>
                ))}
                {paths.length + loaded.data.binary.length + loaded.data.large.length === 0 && (
                  <li className="px-2 py-1 text-meta text-muted-foreground">
                    {t("editor.no_files")}
                  </li>
                )}
              </ul>
            )}
            {(refs.data?.next ?? null) !== null && (
              <p className="border-t px-3 py-2 text-meta text-muted-foreground">
                {t("editor.branches_truncated")}
              </p>
            )}
          </section>
          <section
            aria-label={t("editor.code")}
            className="flex min-h-[480px] min-w-0 flex-col lg:min-h-0"
          >
            <div className="flex h-9 shrink-0 items-center gap-2 border-b px-3 text-meta">
              {current !== undefined ? (
                <>
                  <span className="truncate font-mono text-foreground" title={`${dir}/${current}`}>
                    {current}
                  </span>
                  {changed.includes(current) && (
                    <span className="text-warning-foreground">{t("editor.modified")}</span>
                  )}
                  {!writable && (
                    <span className="text-muted-foreground">{t("editor.read_only")}</span>
                  )}
                  {external ? (
                    <Tabs
                      className="ms-auto"
                      value={view}
                      onValueChange={(v) => setView(v === "json" ? "json" : "form")}
                    >
                      <TabsList variant="segmented" size="sm" aria-label={t("ext.view")}>
                        <TabsTab value="form">{t("ext.view_form")}</TabsTab>
                        <TabsTab value="json">{t("ext.view_json")}</TabsTab>
                      </TabsList>
                    </Tabs>
                  ) : (
                    <span className="ms-auto hidden items-center gap-1 text-muted-foreground sm:flex">
                      <Kbd>Ctrl</Kbd>
                      <Kbd>S</Kbd>
                      {t("editor.save_hint")}
                    </span>
                  )}
                </>
              ) : (
                <span className="text-muted-foreground">{t("editor.code")}</span>
              )}
            </div>
            <div className="min-h-0 flex-1">
              {form ? (
                <ExternalForm
                  value={files[EXTERNAL_FILE] ?? ""}
                  onChange={(v) => setEdits((x) => ({ ...x, [EXTERNAL_FILE]: v }))}
                  readOnly={!writable}
                  onOpenJson={() => setView("json")}
                />
              ) : current !== undefined ? (
                <CodeEditor
                  root={`${dir}@${branch}`}
                  path={current}
                  value={files[current] ?? ""}
                  onChange={(v) => setEdits((x) => ({ ...x, [current]: v }))}
                  onSave={() => void save()}
                  readOnly={!writable}
                  typesOverlay={types.data?.env_d_ts}
                  npmTypes={npmTypes.data?.files}
                  diagnostics={diagnostics}
                  files={files}
                  label={t("editor.code_label", { path: current })}
                />
              ) : loaded.data ? (
                <div className="flex h-full items-center justify-center p-6 text-center text-body text-muted-foreground">
                  {t("editor.no_file_open")}
                </div>
              ) : (
                <Skeleton className="h-full w-full rounded-none" />
              )}
            </div>
            {diagnostics.length > 0 && (
              <div className="flex max-h-40 shrink-0 flex-col border-t">
                <h3 className="flex h-8 shrink-0 items-center gap-2 px-3 font-medium text-micro text-muted-foreground uppercase tracking-wide">
                  {t("editor.diagnostics")}
                  <span className="rounded-sm bg-muted px-1 tabular-nums">
                    {formatNumber(diagnostics.length)}
                  </span>
                </h3>
                <ul aria-label={t("editor.diagnostics")} className="overflow-auto pb-1">
                  {diagnostics.map((d, i) => (
                    <li
                      // biome-ignore lint/suspicious/noArrayIndexKey: diagnostics have no id
                      key={i}
                    >
                      <button
                        type="button"
                        className="flex w-full min-w-0 items-start gap-2 px-3 py-1 text-start font-mono text-mono outline-none hover:bg-muted focus-visible:bg-muted"
                        onClick={() => d.file && setActive(d.file)}
                      >
                        {d.severity === "warning" ? (
                          <TriangleAlert
                            aria-label={t("editor.warning")}
                            className="mt-0.5 size-3.5 shrink-0 text-warning-foreground"
                          />
                        ) : (
                          <CircleAlert
                            aria-label={t("editor.error")}
                            className="mt-0.5 size-3.5 shrink-0 text-destructive-foreground"
                          />
                        )}
                        <span className="min-w-0 break-all">
                          <span className="text-muted-foreground">
                            {d.file ?? ""}
                            {d.line ? `:${d.line}:${d.column ?? 1}` : ""} [{d.source}]
                          </span>{" "}
                          {d.message}
                        </span>
                      </button>
                    </li>
                  ))}
                </ul>
              </div>
            )}
            <div
              className="flex h-7 shrink-0 items-center gap-3 border-t bg-muted px-3 text-meta text-muted-foreground"
              role="status"
            >
              {lastBuild ? (
                <span
                  className={cn(
                    "flex min-w-0 items-center gap-1.5 truncate",
                    lastBuild.status === "failed" && "text-destructive-foreground",
                  )}
                >
                  <span
                    aria-hidden
                    className={cn(
                      "size-1.5 shrink-0 rounded-full",
                      lastBuild.status === "ready"
                        ? "bg-success"
                        : lastBuild.status === "failed"
                          ? "bg-destructive"
                          : "bg-info",
                    )}
                  />
                  <span className="truncate">
                    {t("editor.last_build", {
                      id: lastBuild.id ?? "",
                      status: lastBuild.status ?? "",
                      ms: lastBuild.build_ms ?? 0,
                    })}
                  </span>
                </span>
              ) : (
                <span className="min-w-0 truncate">
                  {t(external ? "ext.not_built" : "editor.not_built")}
                </span>
              )}
              {errors > 0 && (
                <span className="text-destructive-foreground tabular-nums">
                  {t("editor.errors", { n: errors })}
                </span>
              )}
              <span className="ms-auto shrink-0 tabular-nums">
                {pending > 0 ? t("editor.unsaved", { n: pending }) : t("editor.clean")}
              </span>
              {current && <span className="hidden shrink-0 sm:inline">{languageOf(current)}</span>}
            </div>
          </section>
        </div>
        {script.data && (
          <div
            className={cn(
              "flex min-w-0 flex-col overflow-hidden rounded-xl border bg-card xl:h-[calc(100dvh-17rem)] xl:min-h-[560px]",
              helper && side === "agent" && "h-[min(640px,calc(100dvh-8rem))] min-h-[420px]",
            )}
          >
            {helper && (
              <div className="flex h-10 shrink-0 items-center border-b px-2">
                <Tabs
                  value={side}
                  onValueChange={(v) => setSide(v === "agent" ? "agent" : "tests")}
                >
                  <TabsList size="sm">
                    <TabsTab value="tests">
                      <FlaskConical aria-hidden className="size-4" />
                      {t("test.title")}
                    </TabsTab>
                    <TabsTab value="agent">
                      <Sparkles aria-hidden className="size-4" />
                      {t("helper.title")}
                    </TabsTab>
                  </TabsList>
                </Tabs>
              </div>
            )}
            <div hidden={helper && side !== "tests"} className="min-h-0 flex-1">
              <TestPanel
                script={script.data}
                build={build}
                lastBuild={lastBuild}
                source={() =>
                  Object.entries(files)
                    .map(([p, text]) => `// file: ${p}\n${text}`)
                    .join("\n")
                }
                bare={helper}
                external={
                  external
                    ? {
                        hooks: manifest?.hooks.map((h) => h.id).filter(Boolean) ?? [],
                        n8n: sources.one(manifest?.external.integration)?.kind === "n8n",
                      }
                    : undefined
                }
              />
            </div>
            {helper && (
              // mounted while hidden: a card approved earlier still lands in the buffer from the Tests tab
              <div hidden={side !== "agent"} className="min-h-0 flex-1">
                <AgentHelper
                  project={project}
                  env={env}
                  memberId={me.member.id}
                  workspace={workspace}
                  storageKey={`script:${script.data.id}`}
                  context={null}
                  suggestions={suggestions}
                  introTitle={t("helper.script_title")}
                  introBody={t("helper.script_body")}
                  onFresh={onAgentEvents}
                  onFocusRequest={focusHelper}
                />
              </div>
            )}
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
                  className="font-mono"
                  required
                  aria-invalid={fileError ? true : undefined}
                />
                {fileError ? (
                  <p role="alert" className="text-destructive-foreground text-meta">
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
                  className="font-mono"
                  required
                  aria-invalid={newBranchError ? true : undefined}
                />
                {newBranchError ? (
                  <p role="alert" className="text-destructive-foreground text-meta">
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
    </div>
  );
}
