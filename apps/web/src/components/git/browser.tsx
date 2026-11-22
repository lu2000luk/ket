// The git repo browser (08 §13, #173): GitHub-style file list with the last commit per entry, breadcrumb, file view
// (highlighting, line links, raw/download, Markdown preview, blame), ref switcher with the deployed marker, commit
// list and per-commit diffs. Every read is a git Op (git_trees.get, git_trees.last_commits, git_blobs.get, git.blame,
// git.log, git_commits.get, git_refs.list, git_repos.get).
import { useInfiniteQuery } from "@tanstack/react-query";
import { Link, useLocation, useNavigate } from "@tanstack/react-router";
import {
  ChevronDown,
  ChevronRight,
  Code2,
  Copy,
  Download,
  File as FileIcon,
  FileText,
  Folder,
  FolderUp,
  History,
  Rocket,
} from "lucide-react";
import { type ComponentProps, type ReactNode, useEffect, useMemo, useState } from "react";
import { useBase, useScope } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card } from "@/components/ui/card";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import {
  Select,
  SelectGroup,
  SelectGroupLabel,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError, useApi, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, formatNumber, locale, type MessageKey, t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { CodeView, type LineRange, lineHash, parseLineHash, useHighlight } from "./code-view";
import { renderMarkdown } from "./highlight";

export type GitView = "tree" | "blob" | "blame" | "commits" | "commit";
export interface GitSearch {
  ref?: string;
  path?: string;
  view?: GitView;
  sha?: string;
  base?: string;
}

const VIEWS: GitView[] = ["tree", "blob", "blame", "commits", "commit"];
const str = (v: unknown, max: number) => {
  // the default search parser turns `ref=1` into a number
  const s = typeof v === "number" ? String(v) : v;
  return typeof s === "string" && s !== "" && s.length <= max ? s : undefined;
};

export function parseGitSearch(s: Record<string, unknown>): GitSearch {
  const out: GitSearch = {
    ref: str(s.ref, 1024),
    path: str(s.path, 4096)?.replace(/^\/+|\/+$/g, "") || undefined,
    view: VIEWS.includes(s.view as GitView) ? (s.view as GitView) : undefined,
    sha: str(s.sha, 1024),
    base: str(s.base, 1024),
  };
  for (const k of Object.keys(out) as (keyof GitSearch)[]) if (out[k] === undefined) delete out[k];
  return out;
}

type Commit = NonNullable<Out<"git.log">["commits"]>[number];
/** A commit's subject line, or its short id when the message is empty (a link always has a name). */
const subject = (c?: { message?: string; sha?: string }) =>
  (c?.message ?? "").split("\n")[0].trim() || shortSha(c?.sha);
/** `key` or its `_one` variant for a count of 1. */
const plural = (key: MessageKey, n: number) =>
  t((n === 1 ? `${key}_one` : key) as MessageKey, { n: formatNumber(n) });
const isReadme = (name: string) => /^readme(\.(md|markdown|txt|rst))?$/i.test(name);
const isMarkdown = (path: string) => /\.(md|markdown)$/i.test(path);
const IMAGE: Record<string, string> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
  svg: "image/svg+xml",
  ico: "image/x-icon",
};
const baseName = (path: string) => path.split("/").pop() ?? path;
const notFound = (e: unknown) => e instanceof ApiError && e.status === 404;

/** A link to the browser with `search` (and a line `hash`). */
export function GitLink({
  search,
  hash,
  className,
  ...rest
}: { search: GitSearch; hash?: string } & Omit<ComponentProps<"a">, "href">) {
  const base = useBase();
  return (
    <Link
      {...rest}
      to={`${base}/git` as "/"}
      search={parseGitSearch(search as Record<string, unknown>) as never}
      hash={hash}
      className={className ?? "underline-offset-4 hover:underline"}
    />
  );
}

function useGo() {
  const base = useBase();
  const navigate = useNavigate();
  return (search: GitSearch, opts: { hash?: string; replace?: boolean } = {}) =>
    navigate({
      to: `${base}/git` as "/",
      search: parseGitSearch(search as Record<string, unknown>) as never,
      hash: opts.hash,
      replace: opts.replace,
    });
}

async function copy(text: string) {
  try {
    // no clipboard API on plain http: report it instead of failing silently
    await navigator.clipboard.writeText(text);
    toast.success(t("repo.copied"));
  } catch {
    toast.error(new Error(t("repo.copy_failed")));
  }
}

// -- page ------------------------------------------------------------------------------------------------------------

export function RepoBrowser({ search }: { search: GitSearch }) {
  const { project } = useScope();
  const go = useGo();
  const repo = useOpQuery<Out<"git_repos.get">>("git_repos.get", { project_id: project.id });
  const refs = useOpQuery<Out<"git_refs.list">>("git_refs.list", {
    project_id: project.id,
    // shortcut: one page of 200 refs; page with `after` if repos grow past that
    limit: 200,
  });
  if (repo.isError) return <QueryError error={repo.error} retry={() => repo.refetch()} />;
  if (!repo.data) return <Skeleton className="h-64 w-full" />;
  const ref = search.ref ?? repo.data.default_branch ?? "main";
  const view = search.view ?? (search.sha ? "commit" : "tree");
  const path = search.path ?? "";
  const codeTab = view === "commits" || view === "commit" ? "commits" : "code";

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-center gap-2">
        <RefSwitcher
          value={ref}
          refs={refs.data?.refs ?? []}
          // a commit view has no meaning on another ref: switch to its files
          onChange={(r) =>
            view === "commit"
              ? go({ ref: r })
              : go({ ref: r, path, view: view === "blame" ? "blob" : view })
          }
        />
        {refs.isError && (
          <p role="alert" className="text-destructive-foreground text-xs">
            {t("repo.refs_failed")}
          </p>
        )}
        <nav aria-label={t("repo.breadcrumb")} className="min-w-0 flex-1">
          <Breadcrumb refName={ref} path={path} view={view} />
        </nav>
        <nav aria-label={t("repo.title")} className="flex rounded-lg bg-muted p-0.5">
          <TabLink on={codeTab === "code"} search={{ ref }} icon={<Code2 aria-hidden />}>
            {t("repo.code")}
          </TabLink>
          <TabLink
            on={codeTab === "commits"}
            search={{ ref, view: "commits", path: path || undefined }}
            icon={<History aria-hidden />}
          >
            {t("repo.commits")}
          </TabLink>
        </nav>
      </div>
      <CompareDeployed repo={repo.data} refName={ref} />
      {view === "tree" && <TreeView refName={ref} path={path} />}
      {(view === "blob" || view === "blame") && (
        <BlobView refName={ref} path={path} blame={view === "blame"} />
      )}
      {view === "commits" && <CommitList refName={ref} path={path} />}
      {view === "commit" && search.sha && (
        <CommitView sha={search.sha} base={search.base} refName={ref} />
      )}
    </div>
  );
}

function TabLink({
  on,
  search,
  icon,
  children,
}: {
  on: boolean;
  search: GitSearch;
  icon: ReactNode;
  children: ReactNode;
}) {
  return (
    <GitLink
      search={search}
      aria-current={on ? "page" : undefined}
      className={cn(
        "flex items-center gap-1.5 rounded-md px-2.5 py-1 font-medium text-sm outline-none transition-colors focus-visible:ring-2 focus-visible:ring-ring [&_svg]:size-4",
        on
          ? "bg-background text-foreground shadow-xs"
          : "text-muted-foreground hover:text-foreground",
      )}
    >
      {icon}
      {children}
    </GitLink>
  );
}

// -- refs --------------------------------------------------------------------------------------------------------------

interface RefItem {
  value: string;
  label: string;
  group: "envs" | "branches" | "tags" | "deployed_refs" | "commit";
  deployed?: boolean;
}

export function refItems(
  refs: NonNullable<Out<"git_refs.list">["refs"]>,
  current: string,
): RefItem[] {
  const deployed = new Map<string, string>();
  for (const r of refs)
    if (r.name?.startsWith("refs/ket/deployed/"))
      deployed.set(r.name.slice("refs/ket/deployed/".length), r.sha ?? "");
  const items: RefItem[] = [];
  for (const r of refs) {
    const name = r.name ?? "";
    if (name.startsWith("refs/heads/env/")) {
      const b = name.slice("refs/heads/".length);
      const slug = b.slice("env/".length);
      items.push({ value: b, label: b, group: "envs", deployed: deployed.get(slug) === r.sha });
    } else if (name.startsWith("refs/heads/")) {
      const b = name.slice("refs/heads/".length);
      items.push({ value: b, label: b, group: "branches" });
    } else if (name.startsWith("refs/tags/")) {
      const tag = name.slice("refs/tags/".length);
      items.push({ value: tag, label: tag, group: "tags" });
    } else if (name.startsWith("refs/ket/deployed/")) {
      const env = name.slice("refs/ket/deployed/".length);
      items.push({ value: name, label: t("repo.deployed_in", { env }), group: "deployed_refs" });
    }
  }
  if (!items.some((i) => i.value === current))
    items.unshift({
      value: current,
      label: /^[0-9a-f]{40}$/i.test(current)
        ? t("repo.commit_ref", { sha: shortSha(current) })
        : current,
      group: "commit",
    });
  return items;
}

function RefSwitcher({
  value,
  refs,
  onChange,
}: {
  value: string;
  refs: NonNullable<Out<"git_refs.list">["refs"]>;
  onChange: (ref: string) => void;
}) {
  const items = useMemo(() => refItems(refs, value), [refs, value]);
  const groups = (["commit", "envs", "branches", "tags", "deployed_refs"] as const).filter((g) =>
    items.some((i) => i.group === g),
  );
  return (
    <Select items={items} value={value} onValueChange={(v) => v && onChange(String(v))}>
      <SelectTrigger aria-label={t("repo.ref")} className="w-auto min-w-40 max-w-72">
        <SelectValue />
      </SelectTrigger>
      <SelectPopup>
        {groups.map((g) => (
          <SelectGroup key={g}>
            {g !== "commit" && <SelectGroupLabel>{t(`repo.${g}`)}</SelectGroupLabel>}
            {items
              .filter((i) => i.group === g)
              .map((i) => (
                <SelectItem key={i.value} value={i.value}>
                  <span className="flex min-w-0 items-center gap-2">
                    <span className="truncate">{i.label}</span>
                    {i.deployed && (
                      <Badge variant="success" size="sm">
                        <Rocket aria-hidden />
                        {t("repo.deployed")}
                      </Badge>
                    )}
                  </span>
                </SelectItem>
              ))}
          </SelectGroup>
        ))}
      </SelectPopup>
    </Select>
  );
}

function CompareDeployed({ repo, refName }: { repo: Out<"git_repos.get">; refName: string }) {
  const env = repo.envs?.find((e) => e.branch === refName);
  if (!env?.head || !env.deployed || env.head === env.deployed || !env.ahead) return null;
  return (
    <p className="text-muted-foreground text-sm">
      <GitLink search={{ ref: refName, sha: env.head, base: env.deployed, view: "commit" }}>
        {plural("repo.compare_deployed", env.ahead)}
      </GitLink>
    </p>
  );
}

// -- breadcrumb ------------------------------------------------------------------------------------------------------

function Breadcrumb({ refName, path, view }: { refName: string; path: string; view: GitView }) {
  const { project } = useScope();
  const parts = path ? path.split("/") : [];
  const commits = view === "commits";
  return (
    <ol className="flex min-w-0 flex-wrap items-center gap-1 font-mono text-sm">
      <li>
        <GitLink
          search={{ ref: refName, view: commits ? "commits" : undefined }}
          className="font-semibold underline-offset-4 hover:underline"
        >
          {project.slug}
        </GitLink>
      </li>
      {parts.map((p, i) => {
        const sub = parts.slice(0, i + 1).join("/");
        const last = i === parts.length - 1;
        return (
          <li key={sub} className="flex min-w-0 items-center gap-1">
            <span aria-hidden className="text-muted-foreground">
              /
            </span>
            {last ? (
              <span aria-current="page" className="break-all font-semibold">
                {p}
              </span>
            ) : (
              <GitLink
                search={{ ref: refName, path: sub, view: commits ? "commits" : undefined }}
                className="break-all underline-offset-4 hover:underline"
              >
                {p}
              </GitLink>
            )}
          </li>
        );
      })}
    </ol>
  );
}

// -- tree --------------------------------------------------------------------------------------------------------------

function Ago({ at }: { at?: string }) {
  if (!at) return null;
  return (
    <time dateTime={at} title={formatDateTime(at)} className="whitespace-nowrap">
      {formatAgo(at)}
    </time>
  );
}

function EmptyRepo({ title, body }: { title: string; body: string }) {
  return (
    <Empty className="rounded-lg border">
      <EmptyHeader>
        <EmptyMedia variant="icon">
          <Folder aria-hidden />
        </EmptyMedia>
        <EmptyTitle>{title}</EmptyTitle>
        <EmptyDescription>{body}</EmptyDescription>
      </EmptyHeader>
    </Empty>
  );
}

function TreeView({ refName, path }: { refName: string; path: string }) {
  const { project } = useScope();
  const input = { project_id: project.id, ref: refName, path };
  const tree = useOpQuery<Out<"git_trees.get">>("git_trees.get", input, { retry: false });
  const last = useOpQuery<Out<"git_trees.last_commits">>("git_trees.last_commits", input, {
    retry: false,
    enabled: tree.isSuccess,
  });

  if (tree.isError) {
    if (notFound(tree.error))
      return path ? (
        <EmptyRepo title={t("repo.not_found")} body={t("repo.not_found_body", { ref: refName })} />
      ) : (
        <EmptyRepo title={t("repo.empty")} body={t("repo.empty_body")} />
      );
    return <QueryError error={tree.error} retry={() => tree.refetch()} />;
  }
  if (!tree.data) return <Skeleton className="h-64 w-full" />;

  const commits = new Map((last.data?.commits ?? []).map((c) => [c.sha, c]));
  const by = new Map((last.data?.entries ?? []).map((e) => [e.name, e.commit]));
  const entries = [...(tree.data.entries ?? [])].sort(
    (a, b) =>
      Number(b.type === "tree") - Number(a.type === "tree") ||
      (a.name ?? "").localeCompare(b.name ?? ""),
  );
  const latest = last.data?.latest ? commits.get(last.data.latest) : undefined;
  const readme = entries.find((e) => e.type === "blob" && isReadme(e.name ?? ""));
  const parent = path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : undefined;

  return (
    <>
      <Card className="gap-0 overflow-hidden py-0">
        <div className="flex min-h-12 flex-wrap items-center gap-x-3 gap-y-1 border-b bg-muted/40 px-4 py-2 text-sm">
          {latest ? (
            <>
              <span className="font-medium">{latest.author?.name}</span>
              <GitLink
                title={subject(latest)}
                search={{ ref: refName, sha: latest.sha, view: "commit" }}
                className="min-w-0 flex-1 truncate text-muted-foreground underline-offset-4 hover:text-foreground hover:underline"
              >
                {subject(latest)}
              </GitLink>
              <span className="font-mono text-muted-foreground text-xs">
                {shortSha(latest.sha)}
              </span>
              <span className="text-muted-foreground">
                <Ago at={latest.committer?.time} />
              </span>
            </>
          ) : (
            <Skeleton className="h-4 w-64" />
          )}
          <GitLink
            search={{ ref: refName, view: "commits", path: path || undefined }}
            className="flex items-center gap-1 font-medium underline-offset-4 hover:underline [&_svg]:size-4"
          >
            <History aria-hidden />
            {t("repo.history")}
          </GitLink>
        </div>
        <div className="overflow-x-auto">
          <table aria-label={t("repo.files")} className="w-full text-sm">
            <thead className="sr-only">
              <tr>
                <th>{t("repo.name")}</th>
                <th className="hidden sm:table-cell">{t("repo.last_commit")}</th>
                <th>{t("repo.age")}</th>
              </tr>
            </thead>
            <tbody className="divide-y">
              {path && (
                <tr>
                  <td colSpan={3} className="px-4 py-2">
                    <GitLink
                      search={{ ref: refName, path: parent }}
                      aria-label={t("repo.parent_dir")}
                      className="flex items-center gap-2 text-muted-foreground hover:text-foreground [&_svg]:size-4"
                    >
                      <FolderUp aria-hidden />
                      ..
                    </GitLink>
                  </td>
                </tr>
              )}
              {entries.map((e) => {
                const c = commits.get(by.get(e.name ?? "") ?? "");
                const dir = e.type === "tree";
                return (
                  <tr key={e.name} className="hover:bg-muted/40">
                    <td className="max-w-0 px-4 py-2 sm:w-1/3">
                      <GitLink
                        search={{ ref: refName, path: e.path, view: dir ? undefined : "blob" }}
                        className="flex min-w-0 items-center gap-2 underline-offset-4 hover:underline [&_svg]:size-4 [&_svg]:shrink-0"
                      >
                        {dir ? (
                          <Folder aria-hidden className="text-sky-600 dark:text-sky-400" />
                        ) : (
                          <FileIcon aria-hidden className="text-muted-foreground" />
                        )}
                        <span className="truncate" title={e.name}>
                          {e.name}
                        </span>
                      </GitLink>
                    </td>
                    <td className="hidden max-w-0 px-4 py-2 text-muted-foreground sm:table-cell">
                      {c ? (
                        <GitLink
                          title={subject(c)}
                          search={{ ref: refName, sha: c.sha, view: "commit" }}
                          className="block truncate underline-offset-4 hover:text-foreground hover:underline"
                        >
                          {subject(c)}
                        </GitLink>
                      ) : last.isPending ? (
                        <Skeleton className="h-4 w-40" />
                      ) : null}
                    </td>
                    <td className="w-1 whitespace-nowrap px-4 py-2 text-right text-muted-foreground">
                      <Ago at={c?.committer?.time} />
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        {last.data?.truncated && (
          <p className="border-t px-4 py-2 text-muted-foreground text-xs">
            {t("repo.scan_truncated")}
          </p>
        )}
      </Card>
      {readme?.path && <Readme refName={refName} path={readme.path} />}
    </>
  );
}

function Readme({ refName, path }: { refName: string; path: string }) {
  const { project } = useScope();
  const blob = useOpQuery<Out<"git_blobs.get">>("git_blobs.get", {
    project_id: project.id,
    ref: refName,
    path,
  });
  return (
    <Card className="gap-0 overflow-hidden py-0">
      <h2 className="flex items-center gap-2 border-b px-4 py-2 font-medium text-sm [&_svg]:size-4">
        <FileText aria-hidden />
        {baseName(path)}
      </h2>
      <div className="px-6 py-4">
        {blob.isError ? (
          <QueryError error={blob.error} />
        ) : blob.data?.encoding !== "utf-8" ? (
          <Skeleton className="h-24 w-full" />
        ) : isMarkdown(path) ? (
          <Markdown text={blob.data.content ?? ""} />
        ) : (
          <pre className="whitespace-pre-wrap font-mono text-xs">{blob.data.content}</pre>
        )}
      </div>
    </Card>
  );
}

// shortcut: relative links and images in Markdown resolve against the dashboard URL, not the repo path
function Markdown({ text }: { text: string }) {
  const [html, setHtml] = useState<string | null>(null);
  useEffect(() => {
    let live = true;
    renderMarkdown(text)
      .then((h) => live && setHtml(h))
      .catch(() => live && setHtml(null));
    return () => {
      live = false;
    };
  }, [text]);
  if (html === null) return <pre className="whitespace-pre-wrap font-mono text-xs">{text}</pre>;
  return (
    <div
      data-testid="markdown"
      className="markdown max-w-none text-sm leading-6"
      // biome-ignore lint/security/noDangerouslySetInnerHtml: sanitized by DOMPurify in renderMarkdown
      dangerouslySetInnerHTML={{ __html: html }}
    />
  );
}

// -- file ----------------------------------------------------------------------------------------------------------------

function decode(blob: Out<"git_blobs.get">): Uint8Array<ArrayBuffer> | string {
  if (blob.encoding === "utf-8") return blob.content ?? "";
  const bin = atob(blob.content ?? "");
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

/** An object URL for the file's bytes, revoked when it changes or unmounts. */
function useObjectUrl(blob: Out<"git_blobs.get"> | undefined, type: string) {
  const [url, setUrl] = useState<string | null>(null);
  useEffect(() => {
    if (!blob || typeof URL.createObjectURL !== "function") return;
    const u = URL.createObjectURL(new Blob([decode(blob)], { type }));
    setUrl(u);
    return () => URL.revokeObjectURL(u);
  }, [blob, type]);
  return url;
}

const textLines = (s: string) => {
  const ls = s.split("\n").map((l) => l.replace(/\r$/, ""));
  if (ls.length > 0 && ls[ls.length - 1] === "") ls.pop();
  return ls;
};

function BlobView({ refName, path, blame }: { refName: string; path: string; blame: boolean }) {
  const { project } = useScope();
  const go = useGo();
  const loc = useLocation();
  const blob = useOpQuery<Out<"git_blobs.get">>(
    "git_blobs.get",
    { project_id: project.id, ref: refName, path },
    { retry: false },
  );
  const text = blob.data?.encoding === "utf-8" ? (blob.data.content ?? "") : null;
  const lines = useMemo(() => (text === null ? [] : textLines(text)), [text]);
  const html = useHighlight(text, path);
  const ext = path.split(".").pop()?.toLowerCase() ?? "";
  const image = IMAGE[ext];
  const svg = image === "image/svg+xml";
  // an SVG opened as a top-level blob: document runs its scripts in this origin, so Raw/Download get plain text
  const raw = useObjectUrl(
    blob.data,
    image && !svg ? image : text !== null ? "text/plain;charset=utf-8" : "application/octet-stream",
  );
  const svgSrc = useObjectUrl(svg ? blob.data : undefined, "image/svg+xml");
  const imgSrc = svg ? svgSrc : raw;
  const [preview, setPreview] = useState(true);
  const selected: LineRange = parseLineHash(loc.hash ?? "");

  if (blob.isError) {
    if (notFound(blob.error))
      return (
        <EmptyRepo title={t("repo.not_found")} body={t("repo.not_found_body", { ref: refName })} />
      );
    return <QueryError error={blob.error} retry={() => blob.refetch()} />;
  }
  if (!blob.data) return <Skeleton className="h-96 w-full" />;

  const select = (n: number, extend: boolean) => {
    const range: [number, number] =
      extend && selected ? [Math.min(selected[0], n), Math.max(selected[0], n)] : [n, n];
    go(
      { ref: refName, path, view: blame ? "blame" : "blob" },
      { hash: lineHash(range), replace: true },
    );
  };
  const md = isMarkdown(path) && text !== null && !blame;

  return (
    <Card className="gap-0 overflow-hidden py-0">
      <div className="flex flex-wrap items-center gap-2 border-b bg-muted/40 px-4 py-2 text-sm">
        <span className="text-muted-foreground">
          {text !== null && `${plural("repo.lines", lines.length)} · `}
          {plural("repo.bytes", blob.data.size ?? 0)}
        </span>
        <div className="ms-auto flex flex-wrap items-center gap-1">
          {md && (
            <fieldset className="me-1 flex rounded-lg bg-muted p-0.5">
              <legend className="sr-only">{t("repo.preview")}</legend>
              {[true, false].map((p) => (
                <button
                  key={String(p)}
                  type="button"
                  aria-pressed={preview === p}
                  onClick={() => setPreview(p)}
                  className={cn(
                    "rounded-md px-2.5 py-0.5 font-medium text-sm outline-none transition-colors focus-visible:ring-2 focus-visible:ring-ring",
                    preview === p
                      ? "bg-background shadow-xs"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  {p ? t("repo.preview") : t("repo.source")}
                </button>
              ))}
            </fieldset>
          )}
          {text !== null && (
            <Button
              size="sm"
              variant="outline"
              render={<GitLink search={{ ref: refName, path, view: blame ? "blob" : "blame" }} />}
            >
              {blame ? t("repo.code") : t("repo.blame")}
            </Button>
          )}
          <Button
            size="sm"
            variant="ghost"
            render={<GitLink search={{ ref: refName, path, view: "commits" }} />}
          >
            {t("repo.history")}
          </Button>
          {raw && (
            <Button
              size="sm"
              variant="ghost"
              render={<a href={raw} target="_blank" rel="noreferrer" />}
            >
              {t("repo.raw")}
            </Button>
          )}
          {raw && (
            <Button
              size="icon-sm"
              variant="ghost"
              aria-label={t("repo.download")}
              render={<a href={raw} download={baseName(path)} />}
            >
              <Download aria-hidden />
            </Button>
          )}
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("repo.copy_path")}
            onClick={() => copy(path)}
          >
            <Copy aria-hidden />
          </Button>
        </div>
      </div>
      {image && imgSrc ? (
        <div className="flex justify-center bg-[repeating-conic-gradient(var(--color-muted)_0_25%,transparent_0_50%)] bg-size-[16px_16px] p-6">
          <img src={imgSrc} alt={path} className="max-h-[70vh] max-w-full" />
        </div>
      ) : text === null ? (
        <p className="px-4 py-8 text-center text-muted-foreground text-sm">{t("repo.binary")}</p>
      ) : md && preview ? (
        <div className="px-6 py-4">
          <Markdown text={text} />
        </div>
      ) : blame ? (
        <BlameView
          refName={refName}
          path={path}
          lines={lines}
          html={html}
          selected={selected}
          onSelect={select}
        />
      ) : (
        <CodeView
          label={t("repo.code_of", { path })}
          lines={lines}
          html={html}
          selected={selected}
          onSelect={select}
        />
      )}
    </Card>
  );
}

function BlameView({
  refName,
  path,
  lines,
  html,
  selected,
  onSelect,
}: {
  refName: string;
  path: string;
  lines: string[];
  html: string[] | null;
  selected: LineRange;
  onSelect: (n: number, extend: boolean) => void;
}) {
  const { project } = useScope();
  const blame = useOpQuery<Out<"git.blame">>("git.blame", {
    project_id: project.id,
    ref: refName,
    path,
  });
  const starts = useMemo(() => {
    const m = new Map<number, string>();
    for (const r of blame.data?.ranges ?? []) if (r.start && r.commit) m.set(r.start, r.commit);
    return m;
  }, [blame.data]);
  if (blame.isError) return <QueryError error={blame.error} retry={() => blame.refetch()} />;
  if (!blame.data) return <Skeleton className="h-96 w-full" />;
  const commits = new Map((blame.data.commits ?? []).map((c) => [c.sha, c]));

  return (
    <>
      {blame.data.truncated && (
        <p className="border-b px-4 py-2 text-muted-foreground text-xs">
          {t("repo.blame_truncated")}
        </p>
      )}
      <CodeView
        label={t("repo.blame_of", { path })}
        lines={lines}
        html={html}
        selected={selected}
        onSelect={onSelect}
        gutter={(n) => {
          const sha = starts.get(n);
          if (!sha) return null;
          const c = commits.get(sha);
          return (
            <span className="flex items-center gap-2">
              <span className="shrink-0 text-[11px]">
                <Ago at={c?.committer?.time} />
              </span>
              <GitLink
                title={subject({ ...c, sha })}
                search={{ ref: refName, sha, view: "commit" }}
                className="min-w-0 truncate text-foreground underline-offset-4 hover:underline"
              >
                {subject({ ...c, sha })}
              </GitLink>
            </span>
          );
        }}
      />
    </>
  );
}

// -- commits ---------------------------------------------------------------------------------------------------------

const dayFormat = new Intl.DateTimeFormat(locale, { dateStyle: "medium" });
const dayOf = (iso?: string) => (iso ? dayFormat.format(new Date(iso)) : "");

function CommitList({ refName, path }: { refName: string; path: string }) {
  const { project } = useScope();
  const api = useApi();
  const input = { project_id: project.id, ref: refName, path: path || undefined, limit: 50 };
  const q = useInfiniteQuery({
    queryKey: ["git.log", input],
    queryFn: ({ pageParam, signal }) =>
      api.op<Out<"git.log">>("git.log", { ...input, after: pageParam }, { signal }),
    initialPageParam: undefined as string | undefined,
    getNextPageParam: (last) => last.next ?? undefined,
    retry: false,
  });

  if (q.isError && !q.data) {
    if (notFound(q.error)) return <EmptyRepo title={t("repo.empty")} body={t("repo.empty_body")} />;
    return <QueryError error={q.error} retry={() => q.refetch()} />;
  }
  if (!q.data) return <Skeleton className="h-64 w-full" />;
  const commits = q.data.pages.flatMap((p) => p.commits ?? []);
  if (commits.length === 0) return <EmptyRepo title={t("repo.no_commits")} body="" />;

  const days: [string, Commit[]][] = [];
  for (const c of commits) {
    const d = dayOf(c.committer?.time);
    const lastDay = days[days.length - 1];
    if (lastDay?.[0] === d) lastDay[1].push(c);
    else days.push([d, [c]]);
  }

  return (
    <section
      aria-label={path ? t("repo.history_of", { path }) : t("repo.commit_list")}
      className="flex flex-col gap-4"
    >
      {days.map(([day, cs]) => (
        // keyed by its first commit: history is not time-ordered (rebases, clock skew), so a day can recur
        <div key={cs[0]?.sha ?? day} className="flex flex-col gap-2">
          <h2 className="font-medium text-muted-foreground text-sm">
            {t("repo.commits_on", { date: day })}
          </h2>
          <Card className="gap-0 overflow-hidden py-0">
            <ul className="divide-y">
              {cs.map((c) => (
                <li key={c.sha} className="flex items-center gap-3 px-4 py-2.5">
                  <div className="flex min-w-0 flex-1 flex-col gap-0.5">
                    <GitLink
                      title={subject(c)}
                      search={{ ref: refName, sha: c.sha, view: "commit" }}
                      className="truncate font-medium text-sm underline-offset-4 hover:underline"
                    >
                      {subject(c)}
                    </GitLink>
                    <span className="truncate text-muted-foreground text-xs">
                      {c.author?.name} · <Ago at={c.committer?.time} />
                    </span>
                  </div>
                  <Button
                    size="xs"
                    variant="outline"
                    className="font-mono"
                    aria-label={t("repo.copy_sha", { sha: c.sha ?? "" })}
                    onClick={() => copy(c.sha ?? "")}
                  >
                    {shortSha(c.sha)}
                  </Button>
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    aria-label={t("repo.browse_at", { sha: shortSha(c.sha) })}
                    render={<GitLink search={{ ref: c.sha }} />}
                  >
                    <Code2 aria-hidden />
                  </Button>
                </li>
              ))}
            </ul>
          </Card>
        </div>
      ))}
      {q.isError && <QueryError error={q.error} retry={() => q.fetchNextPage()} />}
      {q.hasNextPage && (
        <Button
          variant="outline"
          className="self-center"
          loading={q.isFetchingNextPage}
          onClick={() => q.fetchNextPage()}
        >
          {t("repo.load_more")}
        </Button>
      )}
    </section>
  );
}

function CommitView({ sha, base, refName }: { sha: string; base?: string; refName: string }) {
  const { project } = useScope();
  const q = useOpQuery<Out<"git_commits.get">>(
    "git_commits.get",
    { project_id: project.id, sha, base },
    { retry: false },
  );
  if (q.isError) {
    if (notFound(q.error))
      return (
        <EmptyRepo title={t("repo.not_found")} body={t("repo.not_found_body", { ref: sha })} />
      );
    return <QueryError error={q.error} retry={() => q.refetch()} />;
  }
  if (!q.data) return <Skeleton className="h-96 w-full" />;
  const { commit, files = [] } = q.data;
  const [title, ...rest] = (commit?.message ?? "").split("\n");
  const body = rest.join("\n").trim();
  const parents = commit?.parents ?? [];
  let shown = 0;

  return (
    <div className="flex flex-col gap-4">
      <Card className="gap-2 px-4 py-3">
        <h2 className="break-words font-semibold text-lg">{title}</h2>
        {body && (
          <pre className="whitespace-pre-wrap font-sans text-muted-foreground text-sm">{body}</pre>
        )}
        <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-muted-foreground text-sm">
          <span>
            {t("repo.authored", {
              name: commit?.author?.name ?? "",
              ago: commit?.committer?.time ? formatAgo(commit.committer.time) : "",
            })}
          </span>
          <span className="font-mono text-xs">{commit?.sha}</span>
          {q.data.base && base ? (
            <span>
              {t("repo.compared_to")}{" "}
              <GitLink
                search={{ ref: refName, sha: q.data.base, view: "commit" }}
                className="font-mono underline-offset-4 hover:underline"
              >
                {shortSha(q.data.base)}
              </GitLink>
            </span>
          ) : (
            parents.length > 0 && (
              <span>
                {parents.length === 1 ? t("repo.parent") : t("repo.parents")}{" "}
                {parents.map((p) => (
                  <GitLink
                    key={p}
                    search={{ ref: refName, sha: p, view: "commit" }}
                    className="me-1 font-mono underline-offset-4 hover:underline"
                  >
                    {shortSha(p)}
                  </GitLink>
                ))}
              </span>
            )
          )}
          <GitLink
            search={{ ref: commit?.sha }}
            className="ms-auto font-medium underline-offset-4 hover:underline"
          >
            {t("repo.browse_at", { sha: shortSha(commit?.sha) })}
          </GitLink>
        </div>
      </Card>
      <p className="text-sm">
        {plural("repo.files_changed", files.length)}{" "}
        <span className="font-mono text-emerald-600 text-xs dark:text-emerald-400">
          +{formatNumber(q.data.additions ?? 0)}
        </span>{" "}
        <span className="font-mono text-red-600 text-xs dark:text-red-400">
          −{formatNumber(q.data.deletions ?? 0)}
        </span>
      </p>
      {q.data.truncated && (
        <p className="text-muted-foreground text-sm">{t("repo.files_truncated")}</p>
      )}
      {files.length === 0 && (
        <p className="text-muted-foreground text-sm">{t("repo.no_changes")}</p>
      )}
      {files.map((f) => {
        // big diffs start collapsed so a wide commit does not put 100k rows on the page
        const n = (f.additions ?? 0) + (f.deletions ?? 0);
        shown += n;
        return (
          <FileDiff
            key={f.path}
            file={f}
            commitSha={commit?.sha ?? sha}
            big={n > DIFF_FILE_LINES || shown > DIFF_TOTAL_LINES}
          />
        );
      })}
    </div>
  );
}

type DiffFile = NonNullable<Out<"git_commits.get">["files"]>[number];

const STATUS_TONE = { added: "success", removed: "error", modified: "info" } as const;

const DIFF_FILE_LINES = 500;
const DIFF_TOTAL_LINES = 2000;

function FileDiff({ file, commitSha, big }: { file: DiffFile; commitSha: string; big: boolean }) {
  const [open, setOpen] = useState(!big);
  const path = file.path ?? "";
  const status = file.status ?? "modified";
  return (
    <Card className="gap-0 overflow-hidden py-0">
      <div className="flex flex-wrap items-center gap-2 border-b bg-muted/40 px-2 py-1.5 text-sm">
        <Button
          size="icon-sm"
          variant="ghost"
          aria-expanded={open}
          aria-label={open ? t("repo.collapse", { path }) : t("repo.expand", { path })}
          onClick={() => setOpen(!open)}
        >
          {open ? <ChevronDown aria-hidden /> : <ChevronRight aria-hidden />}
        </Button>
        <span className="min-w-0 flex-1 break-all font-mono text-xs">{path}</span>
        <Badge variant={STATUS_TONE[status]} size="sm">
          {t(`repo.status_${status}`)}
        </Badge>
        <span className="font-mono text-xs">
          <span className="text-emerald-600 dark:text-emerald-400">+{file.additions ?? 0}</span>{" "}
          <span className="text-red-600 dark:text-red-400">−{file.deletions ?? 0}</span>
        </span>
        {status !== "removed" && (
          <Button
            size="xs"
            variant="ghost"
            render={<GitLink search={{ ref: commitSha, path, view: "blob" }} />}
          >
            {t("repo.view_file")}
          </Button>
        )}
      </div>
      {!open && big && !file.binary && !file.too_large && (
        <div className="px-4 py-3">
          <Button size="sm" variant="outline" onClick={() => setOpen(true)}>
            {t("repo.load_diff", {
              n: formatNumber((file.additions ?? 0) + (file.deletions ?? 0)),
            })}
          </Button>
        </div>
      )}
      {open &&
        (file.binary ? (
          <p className="px-4 py-3 text-muted-foreground text-sm">{t("repo.binary_diff")}</p>
        ) : file.too_large ? (
          <p className="px-4 py-3 text-muted-foreground text-sm">{t("repo.too_large")}</p>
        ) : (
          <div className="overflow-x-auto font-mono text-xs leading-5">
            <table aria-label={t("repo.diff_of", { path })} className="w-full border-collapse">
              <tbody>
                {(file.hunks ?? []).map((h) => (
                  <Hunk key={`${h.old_start}-${h.new_start}`} hunk={h} />
                ))}
              </tbody>
            </table>
          </div>
        ))}
    </Card>
  );
}

function Hunk({ hunk }: { hunk: NonNullable<DiffFile["hunks"]>[number] }) {
  let o = hunk.old_start ?? 1;
  let n = hunk.new_start ?? 1;
  return (
    <>
      <tr className="bg-sky-50 text-muted-foreground dark:bg-sky-400/10">
        <td colSpan={3} className="px-3 py-0.5">
          @@ -{hunk.old_start},{hunk.old_lines} +{hunk.new_start},{hunk.new_lines} @@
        </td>
      </tr>
      {(hunk.lines ?? []).map((l, i) => {
        const k = l[0];
        const row = k === "+" ? [null, n++] : k === "-" ? [o++, null] : [o++, n++];
        return (
          <tr
            // biome-ignore lint/suspicious/noArrayIndexKey: hunk lines are positional
            key={i}
            className={cn(
              k === "+" && "bg-emerald-50 dark:bg-emerald-400/10",
              k === "-" && "bg-red-50 dark:bg-red-400/10",
            )}
          >
            <td className="w-1 select-none px-2 text-right text-muted-foreground/70 tabular-nums">
              {row[0]}
            </td>
            <td className="w-1 select-none px-2 text-right text-muted-foreground/70 tabular-nums">
              {row[1]}
            </td>
            <td className="whitespace-pre pr-4">
              <span aria-hidden className="inline-block w-4 select-none text-muted-foreground">
                {k === " " ? "" : k === "-" ? "−" : k}
              </span>
              <span className="sr-only">
                {k === "+"
                  ? `${t("repo.line_added")} `
                  : k === "-"
                    ? `${t("repo.line_removed")} `
                    : ""}
              </span>
              {l.slice(1)}
            </td>
          </tr>
        );
      })}
    </>
  );
}
