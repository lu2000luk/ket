// Editing the repo in place (08 §13, like GitHub): edit a file in Monaco with Preview and Changes tabs, rename or
// move it by editing its path, create files, upload files by drag and drop, delete files and directories. Every
// change is one git_commits.create call (the same ref-update pipeline as a push: hooks, branch protection, builds
// and deploys behave identically) from the commit dialog: straight to the branch, or onto a new branch, with a
// deploy request / promotion when the source is an env branch. A branch that moved since the editor opened answers
// 409 with its new head: the dialog offers to commit on top (rebase, when the files are untouched), to put this
// version on top anyway, or to commit to a new branch from what was opened.
import { useQueryClient } from "@tanstack/react-query";
import { useNavigate } from "@tanstack/react-router";
import { AlertTriangle, FileUp, Info, Trash2, Upload, X } from "lucide-react";
import { type DragEvent, type FormEvent, type ReactNode, useEffect, useRef, useState } from "react";
import { ErrorFix } from "@/components/error-fix";
import { useForgeBranch, useForgeLinks } from "@/components/forges/source-banner";
import { Panel } from "@/components/page";
import { CodeEditor, DiffEditor } from "@/components/scripts/editor-loader";
import { EnvLink, useBase, useScope } from "@/components/scripts/parts";
import { NoAccess, QueryError } from "@/components/states";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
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
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import { Textarea } from "@/components/ui/textarea";
import { ApiError, invalidateOp, useApi, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { can, envSwitch } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { EmptyRepo, formatSize, Markdown } from "./browser";
import {
  baseName,
  branchesOf,
  dirName,
  GitLink,
  isMarkdown,
  refInfo,
  useGo,
  useRepo,
} from "./shared";

/** One change of a commit, as git_commits.create takes it. */
export interface Change {
  path: string;
  content?: string;
  encoding?: "utf-8" | "base64";
  delete?: boolean;
  from_path?: string;
}

/** The server's limits (git_commits.create): 5 MiB per file, 50 MiB per commit. */
const MAX_FILE = 5 * 1024 * 1024;
const MAX_TOTAL = 50 * 1024 * 1024;

/** A path the server accepts: no empty, `.`, `..` or `.git` segment. */
export function pathError(path: string): string | null {
  const p = path.trim();
  if (!p || p.endsWith("/")) return t("repo.path_required");
  const segs = p.replace(/^\/+/, "").split("/");
  if (segs.some((s) => s === "" || s === "." || s === ".." || s.toLowerCase() === ".git"))
    return t("repo.path_invalid");
  return null;
}

/** `<name>-patch-<n>`, the first that is not a branch yet. */
export function patchBranch(name: string | undefined, branches: string[]) {
  const who =
    (name ?? "")
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "") || "edit";
  for (let n = 1; ; n++) if (!branches.includes(`${who}-patch-${n}`)) return `${who}-patch-${n}`;
}

function useBeforeUnload(dirty: boolean) {
  useEffect(() => {
    if (!dirty) return;
    const warn = (e: BeforeUnloadEvent) => e.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [dirty]);
}

/** The branch head when the editor opened: the commit's expected parent (conflict detection). */
function useOpenedHead(refName: string) {
  const { repo, refs } = useRepo();
  const [base, setBase] = useState<string | null>(null);
  const info = refInfo(repo.data, refs.data?.refs, refName);
  useEffect(() => {
    if (base === null && refs.data) setBase(info.head ?? "");
  }, [base, refs.data, info.head]);
  return { base, info, ready: base !== null && !!repo.data, refsError: refs.error };
}

// -- edit / new ----------------------------------------------------------------------------------------------------

type Tab = "edit" | "preview" | "changes";

export function EditView({
  refName,
  path,
  isNew,
}: {
  refName: string;
  path: string;
  isNew: boolean;
}) {
  const { project } = useScope();
  const api = useApi();
  const go = useGo();
  const { base, info, ready, refsError } = useOpenedHead(refName);
  const blob = useOpQuery<Out<"git_blobs.get">>(
    "git_blobs.get",
    { project_id: project.id, ref: base ?? "", path },
    { enabled: !isNew && !!base, retry: false },
  );
  const original = isNew ? "" : blob.data?.encoding === "utf-8" ? (blob.data.content ?? "") : null;
  const [content, setContent] = useState<string | null>(isNew ? "" : null);
  const [target, setTarget] = useState(isNew ? (path ? `${path}/` : "") : path);
  const [tab, setTab] = useState<Tab>("edit");
  const [committing, setCommitting] = useState(false);
  const [pathErr, setPathErr] = useState<string | null>(null);
  const [checking, setChecking] = useState(false);
  useEffect(() => {
    if (content === null && original !== null) setContent(original);
  }, [content, original]);
  const renamed = !isNew && target.trim() !== path;
  const dirty = content !== null && (content !== original || renamed || isNew);
  useBeforeUnload(dirty && !committing);

  if (!can(project, "scripts:write")) return <NoAccess />;
  if (refsError) return <QueryError error={refsError} />;
  if (!ready) return <Skeleton className="h-96 w-full" />;
  if (!info.branch && base !== "")
    return (
      <EmptyRepo title={t("repo.edit_needs_branch")} body={t("repo.edit_needs_branch_body")} />
    );
  if (blob.isError) return <QueryError error={blob.error} retry={() => blob.refetch()} />;
  if (!isNew && blob.data && blob.data.encoding !== "utf-8")
    return <EmptyRepo title={t("repo.binary_edit")} body={t("repo.binary_edit_body")} />;
  if (content === null) return <Skeleton className="h-96 w-full" />;

  const file = target.trim().replace(/^\/+/, "");
  const cancel = () =>
    isNew
      ? go({ ref: refName, path: path || undefined })
      : go({ ref: refName, path, view: "blob" });

  // GitHub refuses to create over an existing file; a rename must not land on one either
  async function review() {
    const err = pathError(file);
    setPathErr(err);
    if (err) return;
    if (isNew || renamed) {
      setChecking(true);
      try {
        await api.op("git_blobs.get", { project_id: project.id, ref: base || refName, path: file });
        setPathErr(t("repo.path_exists"));
        return;
      } catch (e) {
        if (!(e instanceof ApiError) || (e.status !== 404 && e.status !== 422)) {
          setPathErr(errorMessage(e));
          return;
        }
        if (e.status === 422) {
          setPathErr(t("repo.path_is_dir"));
          return;
        }
      } finally {
        setChecking(false);
      }
    }
    setCommitting(true);
  }

  const change: Change = renamed
    ? { path: file, from_path: path, content: content ?? "" }
    : { path: file, content: content ?? "" };
  const message = isNew
    ? t("repo.msg_create", { name: baseName(file) })
    : renamed
      ? t("repo.msg_rename", { from: path, to: file })
      : t("repo.msg_update", { name: baseName(file) });

  return (
    <Panel className="overflow-hidden">
      <div className="flex min-h-12 flex-wrap items-center gap-2 border-b px-3 py-2">
        <div className="flex min-w-0 flex-1 items-center gap-2 text-body">
          <span className="shrink-0 font-medium">{project.slug} /</span>
          <Input
            aria-label={t("repo.file_path")}
            placeholder={t("repo.file_path_placeholder")}
            value={target}
            onChange={(e) => {
              setTarget(e.target.value);
              setPathErr(null);
            }}
            aria-invalid={pathErr ? true : undefined}
            className="max-w-xl font-mono"
          />
          <span className="hidden shrink-0 text-meta text-muted-foreground sm:inline">
            {t("repo.in_branch", { branch: refName })}
          </span>
        </div>
        <div className="ms-auto flex items-center gap-2">
          <Button variant="ghost" onClick={cancel}>
            {t("repo.cancel_changes")}
          </Button>
          <Button onClick={() => void review()} loading={checking} disabled={!dirty}>
            {t("repo.commit_changes")}
          </Button>
        </div>
        {pathErr && (
          <p role="alert" className="basis-full text-destructive-foreground text-meta">
            {pathErr}
          </p>
        )}
      </div>
      <div className="flex items-center gap-2 border-b px-3 py-1.5">
        <SegmentedControl size="sm" aria-label={t("repo.editor_mode")}>
          {(["edit", ...(isMarkdown(file) ? ["preview"] : []), "changes"] as Tab[]).map((k) => (
            <SegmentedControlItem
              key={k}
              aria-pressed={tab === k}
              data-pressed={tab === k ? "" : undefined}
              onClick={() => setTab(k)}
            >
              {t(`repo.tab_${k}`)}
            </SegmentedControlItem>
          ))}
        </SegmentedControl>
        {dirty && <span className="text-meta text-muted-foreground">{t("repo.unsaved")}</span>}
      </div>
      <div className="h-[62vh] min-h-96">
        {tab === "edit" ? (
          <CodeEditor
            root={`git/${refName}`}
            path={file || "untitled"}
            value={content}
            onChange={setContent}
            onSave={() => void review()}
            label={t("repo.editing", { path: file || t("repo.new_file") })}
          />
        ) : tab === "preview" ? (
          <div className="h-full overflow-auto px-6 py-5 lg:px-8">
            <Markdown text={content} refName={refName} dir={dirName(file)} />
          </div>
        ) : (
          <DiffEditor
            path={file || "untitled"}
            original={original ?? ""}
            modified={content}
            label={t("repo.changes_of", { path: file })}
          />
        )}
      </div>
      {committing && (
        <CommitDialog
          refName={refName}
          base={base || undefined}
          changes={[change]}
          defaultMessage={message}
          onClose={() => setCommitting(false)}
          onDone={(branch) => go({ ref: branch, path: file, view: "blob" })}
        />
      )}
    </Panel>
  );
}

// -- upload --------------------------------------------------------------------------------------------------------

interface Picked {
  name: string;
  size: number;
  b64: string;
}

/** Bytes as base64 (chunked: String.fromCharCode on a whole file overflows the call stack). */
export function toBase64(bytes: Uint8Array) {
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000)
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}

export function UploadView({ refName, dir }: { refName: string; dir: string }) {
  const { project } = useScope();
  const go = useGo();
  const { base, info, ready } = useOpenedHead(refName);
  const [files, setFiles] = useState<Picked[]>([]);
  const [over, setOver] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [committing, setCommitting] = useState(false);
  const input = useRef<HTMLInputElement>(null);
  useBeforeUnload(files.length > 0 && !committing);

  if (!can(project, "scripts:write")) return <NoAccess />;
  if (!ready) return <Skeleton className="h-64 w-full" />;
  if (!info.branch && base !== "")
    return (
      <EmptyRepo title={t("repo.edit_needs_branch")} body={t("repo.edit_needs_branch_body")} />
    );

  async function add(list: FileList | File[]) {
    setError(null);
    const picked: Picked[] = [];
    for (const f of Array.from(list)) {
      if (f.size > MAX_FILE) {
        setError(t("repo.file_too_big", { name: f.name }));
        continue;
      }
      picked.push({
        name: f.name,
        size: f.size,
        b64: toBase64(new Uint8Array(await f.arrayBuffer())),
      });
    }
    setFiles((cur) => {
      const next = [...cur.filter((c) => !picked.some((p) => p.name === c.name)), ...picked];
      if (next.reduce((n, f) => n + f.size, 0) > MAX_TOTAL) {
        setError(t("repo.upload_too_big"));
        return cur;
      }
      return next;
    });
  }

  const onDrop = (e: DragEvent) => {
    e.preventDefault();
    setOver(false);
    void add(e.dataTransfer.files);
  };
  const at = (name: string) => (dir ? `${dir}/${name}` : name);

  return (
    <div className="flex flex-col gap-4">
      <p className="text-body text-muted-foreground">
        {t("repo.upload_into", { dir: dir || "/", branch: refName })}
      </p>
      <button
        type="button"
        onClick={() => input.current?.click()}
        onDragOver={(e) => {
          e.preventDefault();
          setOver(true);
        }}
        onDragLeave={() => setOver(false)}
        onDrop={onDrop}
        aria-label={t("repo.drop_files")}
        className={cn(
          "flex min-h-48 flex-col items-center justify-center gap-2 rounded-xl border border-dashed bg-muted/30 px-6 py-10 text-center outline-none focus-visible:ring-2 focus-visible:ring-ring",
          over && "border-brand bg-brand-subtle",
        )}
      >
        <FileUp aria-hidden className="size-5 text-muted-foreground" />
        <span className="font-medium text-body">{t("repo.drop_files")}</span>
        <span className="text-meta text-muted-foreground">{t("repo.drop_files_hint")}</span>
      </button>
      <input
        ref={input}
        type="file"
        multiple
        hidden
        data-testid="upload-input"
        onChange={(e) => {
          if (e.target.files) void add(e.target.files);
          e.target.value = "";
        }}
      />
      <ErrorFix error={error} className="text-body" />
      {files.length > 0 && (
        <Panel className="overflow-hidden">
          <ul aria-label={t("repo.files_to_upload")} className="divide-y">
            {files.map((f) => (
              <li key={f.name} className="flex h-9 items-center gap-3 px-4 text-body">
                <Upload aria-hidden className="size-4 shrink-0 text-muted-foreground" />
                <span className="min-w-0 flex-1 truncate font-mono text-mono">{at(f.name)}</span>
                <span className="text-meta text-muted-foreground tabular-nums">
                  {formatSize(f.size)}
                </span>
                <Button
                  size="icon-xs"
                  variant="ghost"
                  aria-label={t("repo.remove_file", { name: f.name })}
                  onClick={() => setFiles((cur) => cur.filter((c) => c.name !== f.name))}
                >
                  <X aria-hidden />
                </Button>
              </li>
            ))}
          </ul>
        </Panel>
      )}
      <div className="flex items-center justify-end gap-2">
        <Button variant="ghost" onClick={() => go({ ref: refName, path: dir || undefined })}>
          {t("repo.cancel_changes")}
        </Button>
        <Button disabled={files.length === 0} onClick={() => setCommitting(true)}>
          {t("repo.commit_changes")}
        </Button>
      </div>
      {committing && (
        <CommitDialog
          refName={refName}
          base={base || undefined}
          changes={files.map((f) => ({ path: at(f.name), content: f.b64, encoding: "base64" }))}
          defaultMessage={t("repo.msg_upload")}
          onClose={() => setCommitting(false)}
          onDone={(branch) => go({ ref: branch, path: dir || undefined })}
        />
      )}
    </div>
  );
}

// -- delete --------------------------------------------------------------------------------------------------------

export function DeleteDialog({
  refName,
  path,
  dir = false,
  onClose,
}: {
  refName: string;
  path: string;
  dir?: boolean;
  onClose: () => void;
}) {
  const go = useGo();
  const { base, ready } = useOpenedHead(refName);
  if (!ready) return null;
  return (
    <CommitDialog
      refName={refName}
      base={base || undefined}
      changes={[{ path, delete: true }]}
      defaultMessage={t("repo.msg_delete", { path })}
      title={dir ? t("repo.delete_dir_named", { path }) : t("repo.delete_file_named", { path })}
      destructive
      onClose={onClose}
      onDone={(branch) => go({ ref: branch, path: dirName(path) || undefined })}
    />
  );
}

// -- commit dialog -------------------------------------------------------------------------------------------------

interface Conflict {
  head: string | null;
  conflicts: string[];
}

export function conflictOf(e: unknown): Conflict | null {
  if (!(e instanceof ApiError) || e.status !== 409 || !("head" in (e.details ?? {}))) return null;
  const d = e.details as { head?: unknown; conflicts?: unknown };
  return {
    head: typeof d.head === "string" ? d.head : null,
    conflicts: Array.isArray(d.conflicts) ? d.conflicts.map(String) : [],
  };
}

export function CommitDialog({
  refName,
  base,
  changes,
  defaultMessage,
  title,
  destructive = false,
  message: given = "",
  failure,
  onClose,
  onDone,
}: {
  refName: string;
  /** the branch head the changes were made on (undefined: an unborn branch) */
  base?: string;
  changes: Change[];
  defaultMessage: string;
  title?: string;
  destructive?: boolean;
  /** the message already typed elsewhere */
  message?: string;
  /** why a first try failed: the dialog opens on the way out */
  failure?: unknown;
  onClose: () => void;
  onDone: (branch: string, out: Out<"git_commits.create">) => void;
}) {
  const scope = useScope();
  const { project } = scope;
  const api = useApi();
  const qc = useQueryClient();
  const navigate = useNavigate();
  const envBase = useBase();
  const { repo, refs } = useRepo();
  const info = refInfo(repo.data, refs.data?.refs, refName);
  const env = info.env;
  const production =
    !!env &&
    envSwitch(
      project.environments.find((e) => e.slug === env.slug),
      "confirm_changes",
    );
  const branches = branchesOf(refs.data?.refs).map((r) =>
    (r.name ?? "").slice("refs/heads/".length),
  );
  const links = useForgeLinks();
  // a protected branch on the forge: what is written to it becomes a pull request (or is refused, as set)
  const on = useForgeBranch(refName);
  const viaPr = on.protected && on.source?.protected === "pull_request";
  const me = (scope as { me?: { member?: { name?: string | null; email?: string } } }).me;

  const [message, setMessage] = useState(given);
  const [description, setDescription] = useState("");
  const [target, setTarget] = useState<"direct" | "branch">(
    info.protected || production ? "branch" : "direct",
  );
  const [branch, setBranch] = useState(() =>
    patchBranch(me?.member?.name || me?.member?.email?.split("@")[0], branches),
  );
  const [confirmProd, setConfirmProd] = useState(false);
  const [propose, setPropose] = useState(true);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(() => (conflictOf(failure) ? null : failure));
  const [conflict, setConflict] = useState<Conflict | null>(() => conflictOf(failure));
  const direct = target === "direct";

  async function commit(opts: { rebase?: boolean; parent?: string; pullRequest?: boolean } = {}) {
    setBusy(true);
    setError(null);
    const subject = message.trim() || defaultMessage;
    const full = description.trim() ? `${subject}\n\n${description.trim()}` : subject;
    const name = direct ? refName : branch.trim();
    const parent = opts.parent ?? base;
    try {
      const out = await api.op<Out<"git_commits.create">>("git_commits.create", {
        project_id: project.id,
        branch: name,
        message: full,
        files: changes,
        ...(direct
          ? parent
            ? {
                parent,
                ...(opts.rebase ? { rebase: true } : {}),
                ...(opts.pullRequest ? { on_conflict: "branch" } : {}),
              }
            : {}
          : { create: true, ...(base ? { from: base } : {}) }),
      });
      // the branch did not move: the editor keeps the change
      if (toast.pullRequest(out.forge)) {
        onClose();
        return;
      }
      let requestId = out.deploy_request_id ?? null;
      let messages = out.messages ?? [];
      // an edit of an env branch on a new branch: promote it into the env (a deploy request when it needs approval)
      if (!direct && env?.env_id && propose) {
        const p = await api.op<Out<"git_branches.promote">>("git_branches.promote", {
          env_id: env.env_id,
          from: name,
          message: subject,
        });
        if (p.status !== "ok") throw new Error(p.reason ?? t("error.unknown"));
        requestId = p.deploy_request_id ?? requestId;
        messages = [...messages, ...(p.messages ?? [])];
        toast.pullRequest(p.forge);
      }
      await Promise.all([
        invalidateOp(qc, "git_refs.list"),
        invalidateOp(qc, "git_repos.get"),
        invalidateOp(qc, "git_trees.get"),
      ]);
      const said = t("repo.committed", { sha: shortSha(out.commit?.sha), branch: name });
      const more = messages.filter((m) => !m.startsWith("building ")).join("\n");
      const url = links.commit(out.forge?.sha);
      if (url && !more)
        toast.action(said, t("forge.commit_link"), () => window.open(url, "_blank", "noopener"));
      else toast.success(said, more || undefined);
      onDone(name, out);
      if (requestId) void navigate({ to: `${envBase}/deploy-requests/${requestId}` as "/" });
    } catch (e) {
      const c = conflictOf(e);
      if (c) setConflict(c);
      else setError(e);
    } finally {
      setBusy(false);
    }
  }

  const submit = (e: FormEvent) => {
    e.preventDefault();
    void commit();
  };
  // a pull request deploys when it is merged, not now
  const needsConfirm = direct && production && !viaPr;
  const invalidBranch =
    !direct && (!branch.trim() || branch.startsWith("env/") || branches.includes(branch.trim()));

  return (
    <Dialog open onOpenChange={(o) => !o && !busy && onClose()}>
      <DialogPopup className="max-w-[560px]">
        <form onSubmit={submit}>
          <DialogHeader>
            <DialogTitle>{title ?? t("repo.commit_changes")}</DialogTitle>
          </DialogHeader>
          <DialogPanel className="flex flex-col gap-4">
            <Field>
              <FieldLabel>{t("repo.commit_message")}</FieldLabel>
              <Input
                value={message}
                placeholder={defaultMessage}
                onChange={(e) => setMessage(e.target.value)}
                maxLength={500}
                autoFocus
              />
            </Field>
            <Field>
              <FieldLabel>
                {t("repo.commit_description")}{" "}
                <span className="font-normal text-muted-foreground">{t("repo.optional")}</span>
              </FieldLabel>
              <Textarea
                value={description}
                onChange={(e) => setDescription(e.target.value)}
                rows={3}
              />
            </Field>
            <RadioGroup
              aria-label={t("repo.commit_target")}
              value={target}
              onValueChange={(v) => {
                setTarget(v as "direct" | "branch");
                setConflict(null);
              }}
              className="gap-2"
            >
              <Choice value="direct" disabled={conflict?.head === null && !!conflict}>
                {t(viaPr ? "forge.commit_pr" : "repo.commit_direct", { branch: refName })}
              </Choice>
              <Choice value="branch">{t("repo.commit_new_branch")}</Choice>
            </RadioGroup>
            {!direct && (
              <Field>
                <FieldLabel>{t("repo.branch_name")}</FieldLabel>
                <Input
                  value={branch}
                  onChange={(e) => setBranch(e.target.value)}
                  className="font-mono"
                  aria-invalid={invalidBranch ? true : undefined}
                />
                {branches.includes(branch.trim()) && (
                  <FieldDescription>{t("repo.branch_exists")}</FieldDescription>
                )}
                {branch.startsWith("env/") && (
                  <FieldDescription>{t("repo.env_reserved")}</FieldDescription>
                )}
              </Field>
            )}
            {env && direct && !viaPr && (
              <Notice tone="warning" title={t("repo.env_commit_title", { env: env.slug ?? "" })}>
                {env.protected
                  ? t("repo.env_commit_request", { env: env.slug ?? "" })
                  : t("repo.env_commit_deploys", { env: env.slug ?? "" })}
              </Notice>
            )}
            {env && !direct && (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
              <label className="flex cursor-pointer items-start gap-2 text-body">
                <Checkbox checked={propose} onCheckedChange={(v) => setPropose(v === true)} />
                <span>
                  {env.protected
                    ? t("repo.propose_request", { env: env.slug ?? "" })
                    : t("repo.propose_deploy", { env: env.slug ?? "" })}
                </span>
              </label>
            )}
            {on.protected && direct && (
              <Notice
                tone={viaPr ? "info" : "warning"}
                title={t("forge.protected_on", { branch: on.name ?? "", forge: on.forge })}
              >
                {viaPr
                  ? t("forge.protected_on_body", { branch: refName })
                  : t("forge.protected_refused")}
              </Notice>
            )}
            {info.protected && direct && !on.protected && (
              <Notice tone="info" title={t("repo.protected_title", { branch: refName })}>
                {t("repo.protected_body")}
              </Notice>
            )}
            {needsConfirm && (
              // biome-ignore lint/a11y/noLabelWithoutControl: the Checkbox renders the control inside the label
              <label className="flex cursor-pointer items-center gap-2 text-body">
                <Checkbox
                  checked={confirmProd}
                  onCheckedChange={(v) => setConfirmProd(v === true)}
                />
                {t("deploy.confirm_production")}
              </label>
            )}
            {conflict && (
              <ConflictNotice
                conflict={conflict}
                refName={refName}
                base={base}
                busy={busy}
                onPullRequest={on.source ? () => void commit({ pullRequest: true }) : undefined}
                onRebase={() => void commit({ rebase: true })}
                onOverwrite={() => conflict.head && void commit({ parent: conflict.head })}
                onBranch={() => {
                  setTarget("branch");
                  setConflict(null);
                }}
              />
            )}
            <ErrorFix error={error} className="text-body" />
          </DialogPanel>
          <DialogFooter>
            <DialogClose render={<Button variant="outline" disabled={busy} />}>
              {t("common.cancel")}
            </DialogClose>
            <Button
              type="submit"
              variant={destructive ? "destructive" : "default"}
              // its label changes once the branch's rules are known
              className="min-w-40"
              loading={busy}
              disabled={(needsConfirm && !confirmProd) || invalidBranch || !!conflict}
            >
              {!direct
                ? t("repo.commit_and_branch")
                : viaPr
                  ? t("forge.open_pr")
                  : t("repo.commit_changes")}
            </Button>
          </DialogFooter>
        </form>
      </DialogPopup>
    </Dialog>
  );
}

function Choice({
  value,
  disabled,
  children,
}: {
  value: string;
  disabled?: boolean;
  children: ReactNode;
}) {
  return (
    // biome-ignore lint/a11y/noLabelWithoutControl: the Radio renders the control inside the label
    <label
      className={cn("flex cursor-pointer items-center gap-2 text-body", disabled && "opacity-64")}
    >
      <Radio value={value} disabled={disabled} />
      {children}
    </label>
  );
}

function Notice({
  tone,
  title,
  children,
}: {
  tone: "warning" | "info" | "error";
  title: string;
  children: ReactNode;
}) {
  return (
    <Alert variant={tone}>
      {tone === "info" ? <Info aria-hidden /> : <AlertTriangle aria-hidden />}
      <AlertTitle>{title}</AlertTitle>
      <AlertDescription>{children}</AlertDescription>
    </Alert>
  );
}

function ConflictNotice({
  conflict,
  refName,
  base,
  busy,
  onRebase,
  onOverwrite,
  onBranch,
  onPullRequest,
}: {
  conflict: Conflict;
  refName: string;
  base?: string;
  busy: boolean;
  onRebase: () => void;
  onOverwrite: () => void;
  onBranch: () => void;
  /** the forge holds the branch: keep the change on a branch of its own and ask there */
  onPullRequest?: () => void;
}) {
  if (conflict.head === null)
    return (
      <Notice tone="error" title={t("repo.conflict_gone", { branch: refName })}>
        <span className="flex flex-col items-start gap-2">
          {t("repo.conflict_gone_body")}
          <Button size="sm" variant="outline" onClick={onBranch}>
            {t("repo.conflict_branch")}
          </Button>
        </span>
      </Notice>
    );
  const clean = conflict.conflicts.length === 0;
  return (
    <Notice
      tone="warning"
      title={t("repo.conflict_title", { branch: refName, sha: shortSha(conflict.head) })}
    >
      <span className="flex flex-col items-start gap-2">
        {clean ? (
          t("repo.conflict_clean")
        ) : (
          <>
            {t("repo.conflict_files")}
            <ul className="list-disc ps-5 font-mono text-mono">
              {conflict.conflicts.map((p) => (
                <li key={p}>{p}</li>
              ))}
            </ul>
          </>
        )}
        {base && (
          <GitLink
            search={{ view: "compare", base, head: conflict.head, ref: refName }}
            target="_blank"
            className="text-foreground underline underline-offset-4"
          >
            {t("repo.conflict_review")}
          </GitLink>
        )}
        <span className="flex flex-wrap gap-2">
          {clean ? (
            <Button size="sm" loading={busy} onClick={onRebase}>
              {t("repo.conflict_rebase")}
            </Button>
          ) : (
            <Button size="sm" variant="outline" loading={busy} onClick={onOverwrite}>
              {t("repo.conflict_overwrite")}
            </Button>
          )}
          <Button size="sm" variant="outline" disabled={busy} onClick={onPullRequest ?? onBranch}>
            {t(onPullRequest ? "forge.save_pr" : "repo.conflict_branch")}
          </Button>
        </span>
      </span>
    </Notice>
  );
}

/** A deploy request link (used by pages that show a commit result). */
export function RequestLink({ id }: { id: string }) {
  return (
    <EnvLink to={`/deploy-requests/${id}`} className="underline underline-offset-4">
      {t("repo.open_request")}
    </EnvLink>
  );
}

export { Trash2 as DeleteIcon };
