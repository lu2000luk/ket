// Shared pieces of the git repo page (08 §13): URL state, links, the repo and ref queries, small display helpers.
import { Link, useNavigate } from "@tanstack/react-router";
import type { ComponentProps } from "react";
import type { PageTab } from "@/components/page";
import { useBase, useScope } from "@/components/scripts/parts";
import { Avatar, AvatarFallback } from "@/components/ui/avatar";
import { ApiError, useOpQuery } from "@/lib/api";
import { formatAgo, formatDateTime, formatNumber, type MessageKey, t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { toast } from "@/lib/toast";
import { cn } from "@/lib/utils";

/** The Repository page's tabs (DESIGN.md: a sub-page is a tab of its parent, never a nested sidebar row). */
export const repoTabs = (base: string): PageTab[] => [
  { label: t("repo.tab_code"), href: `${base}/git` },
  { label: t("nav.deploy_requests"), href: `${base}/deploy-requests` },
];

/** The Repository page's title, `org / project` like GitHub. */
export function RepoTitle() {
  const { org, project } = useScope();
  return (
    <span className="flex min-w-0 items-center gap-1.5">
      <span className="text-muted-foreground">{org.slug}</span>
      <span aria-hidden className="text-muted-foreground">
        /
      </span>
      <span className="truncate">{project.slug}</span>
    </span>
  );
}

export type GitView =
  | "tree"
  | "blob"
  | "blame"
  | "commits"
  | "commit"
  | "edit"
  | "new"
  | "upload"
  | "branches"
  | "tags"
  | "compare";

export interface GitSearch {
  ref?: string;
  path?: string;
  view?: GitView;
  sha?: string;
  base?: string;
  /** compare head */
  head?: string;
  /** diff layout of commit and compare views */
  diff?: "split" | "unified";
}

const VIEWS: GitView[] = [
  "tree",
  "blob",
  "blame",
  "commits",
  "commit",
  "edit",
  "new",
  "upload",
  "branches",
  "tags",
  "compare",
];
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
    head: str(s.head, 1024),
    diff: s.diff === "split" || s.diff === "unified" ? s.diff : undefined,
  };
  for (const k of Object.keys(out) as (keyof GitSearch)[]) if (out[k] === undefined) delete out[k];
  return out;
}

export type Commit = NonNullable<Out<"git.log">["commits"]>[number];
export type GitRef = NonNullable<Out<"git_refs.list">["refs"]>[number];
export type Repo = Out<"git_repos.get">;
export type RepoEnv = NonNullable<Repo["envs"]>[number];

/** A commit's subject line, or its short id when the message is empty (a link always has a name). */
export const subject = (c?: { message?: string; sha?: string }) =>
  (c?.message ?? "").split("\n")[0].trim() || shortSha(c?.sha);
/** `key` or its `_one` variant for a count of 1. */
export const plural = (key: MessageKey, n: number) =>
  t((n === 1 ? `${key}_one` : key) as MessageKey, { n: formatNumber(n) });
export const baseName = (path: string) => path.split("/").pop() ?? path;
export const dirName = (path: string) =>
  path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : "";
export const notFound = (e: unknown) => e instanceof ApiError && e.status === 404;
export const isReadme = (name: string) => /^readme(\.(md|markdown|txt|rst))?$/i.test(name);
export const isMarkdown = (path: string) => /\.(md|markdown)$/i.test(path);
export const isSha = (s: string) => /^[0-9a-f]{40}$/i.test(s);

/** Whether a protected-branch glob (`*` only, as on the server) matches `branch`. */
export function globMatch(patterns: string[] | undefined, branch: string) {
  return (patterns ?? []).some((p) => {
    const re = p.replace(/[.+?^$()|[\]{}\\]/g, "\\$&").replace(/\*/g, ".*");
    return new RegExp(`^${re}$`, "s").test(branch);
  });
}

/**
 * A repo path for `href` written in the Markdown file of directory `dir` (`/x` = the repo root), or null for
 * anchors, other schemes and paths that leave the repo.
 */
export function resolveRepoPath(dir: string, href: string): string | null {
  if (!href || href.startsWith("#") || /^[a-z][a-z0-9+.-]*:/i.test(href) || href.startsWith("//"))
    return null;
  const clean = href.split(/[?#]/)[0];
  const parts = clean.startsWith("/") ? [] : dir.split("/").filter(Boolean);
  for (const seg of clean.split("/")) {
    if (seg === "" || seg === ".") continue;
    if (seg === "..") {
      if (parts.length === 0) return null;
      parts.pop();
    } else parts.push(decodeURIComponent(seg));
  }
  return parts.join("/");
}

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

export function useGo() {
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

/** The app URL of a browser view (for Markdown links, which are plain anchors). */
export function useGitHref() {
  const base = useBase();
  return (search: GitSearch) => {
    const q = new URLSearchParams();
    for (const [k, v] of Object.entries(parseGitSearch(search as Record<string, unknown>)))
      q.set(k, String(v));
    return `${base}/git?${q}`;
  };
}

export async function copy(text: string) {
  try {
    // no clipboard API on plain http: report it instead of failing silently
    await navigator.clipboard.writeText(text);
    toast.success(t("repo.copied"));
  } catch {
    toast.error(new Error(t("repo.copy_failed")));
  }
}

export function Ago({ at, className }: { at?: string; className?: string }) {
  if (!at) return null;
  return (
    <time dateTime={at} title={formatDateTime(at)} className={cn("whitespace-nowrap", className)}>
      {formatAgo(at)}
    </time>
  );
}

const initials = (name?: string) =>
  (name ?? "?")
    .split(/[\s._-]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((w) => w[0]?.toUpperCase())
    .join("") || "?";

/** The author's initials in a circle (git has no avatars; commits carry a name and an email). */
export function AuthorAvatar({ name, className }: { name?: string; className?: string }) {
  return (
    <Avatar aria-hidden className={cn("size-5 text-[10px]", className)}>
      <AvatarFallback className="border bg-background text-muted-foreground">
        {initials(name)}
      </AvatarFallback>
    </Avatar>
  );
}

/** The repo, its refs (one page of 200) and what the current ref is. */
/** The branch git views open on and branch from: the current environment's (`env/<slug>`), not the clone HEAD. */
export function useEnvBranch() {
  return `env/${useScope().env.slug}`;
}

export function useRepo() {
  const { project } = useScope();
  const repo = useOpQuery<Out<"git_repos.get">>("git_repos.get", { project_id: project.id });
  const refs = useOpQuery<Out<"git_refs.list">>("git_refs.list", {
    project_id: project.id,
    // shortcut: one page of 200 refs (the Op maximum); page with `after` if repos grow past that
    limit: 200,
  });
  return { repo, refs };
}

export interface RefInfo {
  /** `refs/heads/<ref>` exists: the ref is a branch (editable) */
  branch: boolean;
  head?: string;
  /** the environment whose branch this is */
  env?: RepoEnv;
  /** a protected free branch */
  protected: boolean;
}

export function refInfo(repo: Repo | undefined, refs: GitRef[] | undefined, ref: string): RefInfo {
  const head = refs?.find((r) => r.name === `refs/heads/${ref}`);
  return {
    branch: !!head,
    head: head?.sha,
    env: repo?.envs?.find((e) => e.branch === ref),
    protected: !ref.startsWith("env/") && globMatch(repo?.protected, ref),
  };
}

export const branchesOf = (refs: GitRef[] | undefined) =>
  (refs ?? []).filter((r) => r.name?.startsWith("refs/heads/"));
export const tagsOf = (refs: GitRef[] | undefined) =>
  (refs ?? []).filter((r) => r.name?.startsWith("refs/tags/"));

/** The panel bar style shared by the latest-commit bar, file headers and list headers. */
export const BAR =
  "flex min-h-11 flex-wrap items-center gap-x-3 gap-y-1 border-b bg-muted/60 px-4 py-2 text-body";
