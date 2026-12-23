// The git repo page (08 §13): GitHub-style repository home (ref switcher with the deployed marker, counts, latest
// commit bar, file list with the last commit per entry, README), file view (highlighting, line links, raw/copy/
// download, Markdown preview, blame), and the tabs to commits, branches, tags and compare. Editing in place lives in
// ./edit.tsx, history and diffs in ./history.tsx, branches and tags in ./refs.tsx. Every read and write is a git Op.
import { useLocation, useRouter } from "@tanstack/react-router";
import {
  ChevronDown,
  Copy,
  Download,
  ExternalLink,
  File as FileIcon,
  FilePlus,
  FileText,
  Folder,
  FolderUp,
  GitBranch,
  GitCommitHorizontal,
  History,
  Link2,
  Pencil,
  Plus,
  Rocket,
  Tag,
  Trash2,
  Upload,
} from "lucide-react";
import { type ReactNode, useEffect, useMemo, useRef, useState } from "react";
import { useForgeLinks } from "@/components/forges/source-banner";
import { Panel } from "@/components/page";
import { useBase, useScope } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { ActionMenu } from "@/components/ui/action-menu";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Menu, MenuItem, MenuPopup, MenuSeparator, MenuTrigger } from "@/components/ui/menu";
import {
  SegmentedControl,
  SegmentedControlItem,
  SlidingIndicator,
} from "@/components/ui/segmented-control";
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
import { useApi, useOpQuery } from "@/lib/api";
import { formatNumber, t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { cn } from "@/lib/utils";
import { CodeView, type LineRange, lineHash, parseLineHash, useHighlight } from "./code-view";
import { DeleteDialog, EditView, UploadView } from "./edit";
import { renderMarkdown } from "./highlight";
import { CommitList, CommitView, CompareView } from "./history";
import { BranchesView, TagsView } from "./refs";
import {
  Ago,
  AuthorAvatar,
  BAR,
  baseName,
  branchesOf,
  copy,
  dirName,
  GitLink,
  type GitRef,
  type GitSearch,
  type GitView,
  isMarkdown,
  isReadme,
  notFound,
  plural,
  type Repo,
  refInfo,
  resolveRepoPath,
  subject,
  tagsOf,
  useEnvBranch,
  useGitHref,
  useGo,
  useRepo,
} from "./shared";

export { GitLink, type GitSearch, type GitView, parseGitSearch } from "./shared";

const IMAGE: Record<string, string> = {
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  gif: "image/gif",
  webp: "image/webp",
  svg: "image/svg+xml",
  ico: "image/x-icon",
};
const extOf = (path: string) => path.split(".").pop()?.toLowerCase() ?? "";
/** Text files above this are not rendered as a line table (Raw and Download still work). */
const MAX_RENDER_BYTES = 1024 * 1024;
const MAX_RENDER_LINES = 20_000;

export function formatSize(n: number) {
  if (n < 1024) return plural("repo.bytes", n);
  const kb = n / 1024;
  return kb < 1024 ? `${kb.toFixed(kb < 10 ? 1 : 0)} KB` : `${(kb / 1024).toFixed(1)} MB`;
}

// -- page ------------------------------------------------------------------------------------------------------------

type Tab = "code" | "commits" | "branches" | "tags" | "compare";
const TAB_OF: Record<GitView, Tab> = {
  tree: "code",
  blob: "code",
  blame: "code",
  edit: "code",
  new: "code",
  upload: "code",
  commits: "commits",
  commit: "commits",
  branches: "branches",
  tags: "tags",
  compare: "compare",
};

export function RepoBrowser({ search }: { search: GitSearch }) {
  const { repo, refs } = useRepo();
  const envBranch = useEnvBranch();
  if (repo.isError)
    return <QueryError error={repo.error} retry={() => repo.refetch()} className="" />;
  if (!repo.data || refs.isLoading) return <Skeleton className="h-64 w-full" />;
  const ref = search.ref ?? envBranch;
  const view = search.view ?? (search.sha ? "commit" : "tree");
  const path = search.path ?? "";
  const allRefs = refs.data?.refs ?? [];

  return (
    <div className="flex min-w-0 flex-col gap-4">
      <RepoTabs
        tab={TAB_OF[view]}
        refName={ref}
        branches={branchesOf(allRefs).length}
        tags={tagsOf(allRefs).length}
      />
      {refs.isError && (
        <p role="alert" className="text-destructive-foreground text-meta">
          {t("repo.refs_failed")}
        </p>
      )}
      {(view === "tree" || view === "blob" || view === "blame") && (
        <CodeToolbar repo={repo.data} refs={allRefs} refName={ref} path={path} view={view} />
      )}
      {view === "commits" && <HistoryToolbar refs={allRefs} refName={ref} path={path} />}
      {(view === "tree" || view === "blob" || view === "blame") && (
        <CompareDeployed repo={repo.data} refName={ref} />
      )}
      {view === "tree" && <TreeView refName={ref} path={path} />}
      {(view === "blob" || view === "blame") && (
        <BlobView refName={ref} path={path} blame={view === "blame"} />
      )}
      {(view === "edit" || view === "new") && (
        <EditView refName={ref} path={path} isNew={view === "new"} />
      )}
      {view === "upload" && <UploadView refName={ref} dir={path} />}
      {view === "commits" && <CommitList refName={ref} path={path} />}
      {view === "commit" && search.sha && (
        <CommitView sha={search.sha} base={search.base} refName={ref} layout={search.diff} />
      )}
      {view === "branches" && <BranchesView />}
      {view === "tags" && <TagsView />}
      {view === "compare" && (
        <CompareView
          base={search.base ?? repo.data.default_branch ?? "main"}
          head={search.head ?? ref}
          layout={search.diff}
        />
      )}
    </div>
  );
}

/** Underline tabs (design update: navigation tabs are underline only, 36px, never wrap). */
function RepoTabs({
  tab,
  refName,
  branches,
  tags,
}: {
  tab: Tab;
  refName: string;
  branches: number;
  tags: number;
}) {
  const items: { id: Tab; label: string; icon: ReactNode; search: GitSearch; count?: number }[] = [
    { id: "code", label: t("repo.code"), icon: <FileText aria-hidden />, search: { ref: refName } },
    {
      id: "commits",
      label: t("repo.commits"),
      icon: <GitCommitHorizontal aria-hidden />,
      search: { ref: refName, view: "commits" },
    },
    {
      id: "branches",
      label: t("repo.branches"),
      icon: <GitBranch aria-hidden />,
      search: { ref: refName, view: "branches" },
      count: branches,
    },
    {
      id: "tags",
      label: t("repo.tags"),
      icon: <Tag aria-hidden />,
      search: { ref: refName, view: "tags" },
      count: tags,
    },
    {
      id: "compare",
      label: t("repo.compare"),
      icon: <GitBranch aria-hidden className="rotate-90" />,
      search: { ref: refName, view: "compare", head: refName },
    },
  ];
  return (
    <nav
      aria-label={t("repo.sections")}
      className="fade-edges relative z-0 -mt-2 flex min-w-0 gap-5 overflow-x-auto border-b [scrollbar-width:none]"
    >
      {items.map((i) => (
        <GitLink
          key={i.id}
          search={i.search}
          aria-current={tab === i.id ? "page" : undefined}
          className={cn(
            "flex h-9 shrink-0 items-center gap-2 font-medium text-body outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset [&_svg]:size-4 [&_svg]:shrink-0",
            tab === i.id
              ? "text-foreground [&_svg]:text-foreground"
              : "text-muted-foreground hover:text-foreground [&_svg]:text-muted-foreground",
          )}
        >
          {i.icon}
          {i.label}
          {i.count !== undefined && (
            <span className="rounded-sm bg-muted px-1.5 text-meta text-muted-foreground tabular-nums">
              {formatNumber(i.count)}
            </span>
          )}
        </GitLink>
      ))}
      <SlidingIndicator className="top-auto bottom-0 z-10 h-0.5 translate-y-0 bg-foreground" />
    </nav>
  );
}

function CodeToolbar({
  repo,
  refs,
  refName,
  path,
  view,
}: {
  repo: Repo;
  refs: GitRef[];
  refName: string;
  path: string;
  view: GitView;
}) {
  const go = useGo();
  const { project } = useScope();
  const info = refInfo(repo, refs, refName);
  const write = can(project, "scripts:write") && info.branch;
  const dir = view === "tree" ? path : dirName(path);
  const links = useForgeLinks();
  const onForge = links.file(refName, path, view === "tree");
  return (
    <div className="flex min-w-0 flex-wrap items-center gap-2">
      <RefSwitcher
        value={refName}
        refs={refs}
        defaultBranch={repo.default_branch}
        onChange={(r) => go({ ref: r, path, view: view === "blame" ? "blob" : view })}
      />
      {!path && (
        <div className="flex items-center gap-1 text-meta">
          <Button
            size="sm"
            variant="ghost"
            render={<GitLink search={{ ref: refName, view: "branches" }} />}
          >
            <GitBranch aria-hidden />
            <span className="tabular-nums">
              {plural("repo.n_branches", branchesOf(refs).length)}
            </span>
          </Button>
          <Button
            size="sm"
            variant="ghost"
            render={<GitLink search={{ ref: refName, view: "tags" }} />}
          >
            <Tag aria-hidden />
            <span className="tabular-nums">{plural("repo.n_tags", tagsOf(refs).length)}</span>
          </Button>
        </div>
      )}
      {path && (
        <nav aria-label={t("repo.breadcrumb")} className="flex min-w-0 flex-1 items-center gap-1">
          <PathCrumbs refName={refName} path={path} />
          <Button
            size="icon-xs"
            variant="ghost"
            aria-label={t("repo.copy_path")}
            title={t("repo.copy_path")}
            onClick={() => copy(path)}
          >
            <Copy aria-hidden />
          </Button>
        </nav>
      )}
      {onForge && (
        <Button
          size="icon-xs"
          variant="ghost"
          aria-label={t("forge.view_on", { forge: links.forge })}
          title={t("forge.view_on", { forge: links.forge })}
          render={<a href={onForge} target="_blank" rel="noreferrer" />}
        >
          <ExternalLink aria-hidden />
        </Button>
      )}
      <div className="ms-auto flex items-center gap-2">
        {view === "tree" && (
          <Button
            size="sm"
            variant="ghost"
            render={<GitLink search={{ ref: refName, view: "commits", path: path || undefined }} />}
          >
            <History aria-hidden />
            {t("repo.history")}
          </Button>
        )}
        {view === "tree" && write && (
          <AddFileMenu refName={refName} dir={dir} canDeleteDir={!!path} />
        )}
      </div>
    </div>
  );
}

function AddFileMenu({
  refName,
  dir,
  canDeleteDir,
}: {
  refName: string;
  dir: string;
  canDeleteDir: boolean;
}) {
  const go = useGo();
  const [del, setDel] = useState(false);
  return (
    <>
      <Menu>
        <MenuTrigger render={<Button size="sm" variant="outline" />}>
          {t("repo.add_file")}
          <ChevronDown aria-hidden className="size-3.5" />
        </MenuTrigger>
        <MenuPopup align="end">
          <MenuItem onClick={() => go({ ref: refName, path: dir || undefined, view: "new" })}>
            <FilePlus aria-hidden />
            {t("repo.new_file")}
          </MenuItem>
          <MenuItem onClick={() => go({ ref: refName, path: dir || undefined, view: "upload" })}>
            <Upload aria-hidden />
            {t("repo.upload_files")}
          </MenuItem>
          {canDeleteDir && (
            <>
              <MenuSeparator />
              <MenuItem variant="destructive" onClick={() => setDel(true)}>
                <Trash2 aria-hidden />
                {t("repo.delete_dir")}
              </MenuItem>
            </>
          )}
        </MenuPopup>
      </Menu>
      {del && <DeleteDialog refName={refName} path={dir} dir onClose={() => setDel(false)} />}
    </>
  );
}

function HistoryToolbar({
  refs,
  refName,
  path,
}: {
  refs: GitRef[];
  refName: string;
  path: string;
}) {
  const go = useGo();
  const { repo } = useRepo();
  return (
    <div className="flex min-w-0 flex-wrap items-center gap-2">
      <RefSwitcher
        value={refName}
        refs={refs}
        defaultBranch={repo.data?.default_branch}
        onChange={(r) => go({ ref: r, path: path || undefined, view: "commits" })}
      />
      {path && (
        <nav aria-label={t("repo.breadcrumb")} className="min-w-0 flex-1">
          <PathCrumbs refName={refName} path={path} commits />
        </nav>
      )}
    </div>
  );
}

// -- refs --------------------------------------------------------------------------------------------------------------

interface RefItem {
  value: string;
  label: string;
  group: "envs" | "branches" | "tags" | "deployed_refs" | "commit";
  deployed?: boolean;
}

export function refItems(refs: GitRef[], current: string): RefItem[] {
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

export function RefSwitcher({
  value,
  refs,
  onChange,
  defaultBranch,
  label = t("repo.ref"),
  className,
}: {
  value: string;
  refs: GitRef[];
  onChange: (ref: string) => void;
  defaultBranch?: string;
  label?: string;
  className?: string;
}) {
  const items = useMemo(() => refItems(refs, value), [refs, value]);
  const groups = (["commit", "envs", "branches", "tags", "deployed_refs"] as const).filter((g) =>
    items.some((i) => i.group === g),
  );
  const current = items.find((i) => i.value === value);
  return (
    <Select items={items} value={value} onValueChange={(v) => v && onChange(String(v))}>
      <SelectTrigger
        size="sm"
        aria-label={label}
        className={cn("w-auto min-w-36 max-w-72 font-medium", className)}
      >
        <span className="flex min-w-0 items-center gap-2">
          {current?.group === "tags" ? (
            <Tag aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          ) : (
            <GitBranch aria-hidden className="size-4 shrink-0 text-muted-foreground" />
          )}
          <SelectValue className="truncate" />
        </span>
      </SelectTrigger>
      <SelectPopup className="max-h-96">
        {groups.map((g) => (
          <SelectGroup key={g}>
            {g !== "commit" && <SelectGroupLabel>{t(`repo.${g}`)}</SelectGroupLabel>}
            {items
              .filter((i) => i.group === g)
              .map((i) => (
                <SelectItem key={i.value} value={i.value}>
                  <span className="flex min-w-0 items-center gap-2">
                    <span className="truncate">{i.label}</span>
                    {i.value === defaultBranch && (
                      <span className="text-meta text-muted-foreground">{t("repo.default")}</span>
                    )}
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

function CompareDeployed({ repo, refName }: { repo: Repo; refName: string }) {
  const env = repo.envs?.find((e) => e.branch === refName);
  if (!env?.head || !env.deployed || env.head === env.deployed || !env.ahead) return null;
  return (
    <p className="flex flex-wrap items-center gap-2 rounded-xl border px-3 py-2 text-body text-muted-foreground">
      <Rocket aria-hidden className="size-4 shrink-0" />
      <GitLink
        search={{ view: "compare", base: env.deployed, head: refName, ref: refName }}
        className="text-foreground underline-offset-4 hover:underline"
      >
        {plural("repo.compare_deployed", env.ahead)}
      </GitLink>
      {env.pending_request_id && <span>· {t("repo.pending_request")}</span>}
    </p>
  );
}

// -- path ------------------------------------------------------------------------------------------------------------

export function PathCrumbs({
  refName,
  path,
  commits = false,
}: {
  refName: string;
  path: string;
  commits?: boolean;
}) {
  const { project } = useScope();
  const parts = path ? path.split("/") : [];
  return (
    <ol className="flex min-w-0 flex-wrap items-center gap-1 text-body">
      <li>
        <GitLink
          search={{ ref: refName, view: commits ? "commits" : undefined }}
          className="font-medium underline-offset-4 hover:underline"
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

export function EmptyRepo({
  title,
  body,
  action,
}: {
  title: string;
  body: string;
  action?: ReactNode;
}) {
  return (
    <Empty className="rounded-xl border py-10">
      <EmptyHeader>
        <EmptyMedia variant="icon">
          <Folder aria-hidden />
        </EmptyMedia>
        <EmptyTitle className="text-section">{title}</EmptyTitle>
        <EmptyDescription>{body}</EmptyDescription>
      </EmptyHeader>
      {action}
    </Empty>
  );
}

/** The newest commit of `path` (or the ref) with the commit count: the bar on top of a file list or file. */
function LatestCommit({ refName, path }: { refName: string; path: string }) {
  const { project } = useScope();
  const q = useOpQuery<Out<"git.log">>(
    "git.log",
    { project_id: project.id, ref: refName, path: path || undefined, limit: 1, count: true },
    { retry: false },
  );
  const c = q.data?.commits?.[0];
  return (
    <div className={BAR} data-testid="latest-commit">
      {c ? (
        <>
          <span className="flex min-w-0 items-center gap-2">
            <AuthorAvatar name={c.author?.name} />
            <span className="shrink-0 font-medium">{c.author?.name}</span>
          </span>
          <GitLink
            title={subject(c)}
            search={{ ref: refName, sha: c.sha, view: "commit" }}
            className="min-w-0 flex-1 truncate text-muted-foreground underline-offset-4 hover:text-foreground hover:underline"
          >
            {subject(c)}
          </GitLink>
          <span className="flex shrink-0 items-center gap-3 text-meta text-muted-foreground">
            <GitLink
              search={{ ref: refName, sha: c.sha, view: "commit" }}
              className="font-mono text-mono underline-offset-4 hover:text-foreground hover:underline"
            >
              {shortSha(c.sha)}
            </GitLink>
            <Ago at={c.committer?.time} />
          </span>
          <GitLink
            search={{ ref: refName, view: "commits", path: path || undefined }}
            className="flex shrink-0 items-center gap-1.5 font-medium underline-offset-4 hover:underline [&_svg]:size-4 [&_svg]:text-muted-foreground"
          >
            <History aria-hidden />
            <span className="tabular-nums">
              {q.data?.total != null
                ? `${plural("repo.n_commits", q.data.total)}${q.data.total_capped ? "+" : ""}`
                : t("repo.history")}
            </span>
          </GitLink>
        </>
      ) : q.isError ? (
        <span className="text-muted-foreground">{t("repo.no_commits")}</span>
      ) : (
        <Skeleton className="h-4 w-72" />
      )}
    </div>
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
  const { repo, refs } = useRepo();
  const write =
    can(project, "scripts:write") && refInfo(repo.data, refs.data?.refs, refName).branch;

  if (tree.isError) {
    if (notFound(tree.error))
      return path ? (
        <EmptyRepo title={t("repo.not_found")} body={t("repo.not_found_body", { ref: refName })} />
      ) : (
        <EmptyRepo
          title={t("repo.empty")}
          body={t("repo.empty_body")}
          action={
            can(project, "scripts:write") && (
              <Button
                size="sm"
                variant="outline"
                render={<GitLink search={{ ref: refName, view: "new" }} />}
              >
                <FilePlus aria-hidden />
                {t("repo.new_file")}
              </Button>
            )
          }
        />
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
  const readme = entries.find((e) => e.type === "blob" && isReadme(e.name ?? ""));
  const parent = path.includes("/") ? path.slice(0, path.lastIndexOf("/")) : undefined;

  return (
    <>
      <Panel className="overflow-hidden">
        <LatestCommit refName={refName} path={path} />
        <div className="overflow-x-auto">
          <table aria-label={t("repo.files")} className="w-full table-fixed text-body">
            <thead className="sr-only">
              <tr>
                <th>{t("repo.name")}</th>
                <th>{t("repo.last_commit")}</th>
                <th>{t("repo.age")}</th>
              </tr>
            </thead>
            <tbody className="divide-y">
              {path && (
                <tr className="h-9 hover:bg-muted/50">
                  <td colSpan={3} className="px-4">
                    <GitLink
                      search={{ ref: refName, path: parent }}
                      aria-label={t("repo.parent_dir")}
                      className="flex items-center gap-2 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-inset [&_svg]:size-4"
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
                  <tr key={e.name} className="h-9 hover:bg-muted/50">
                    <td className="w-[45%] px-4 sm:w-1/3">
                      <GitLink
                        search={{ ref: refName, path: e.path, view: dir ? undefined : "blob" }}
                        className="flex min-w-0 items-center gap-2 rounded-sm outline-none hover:underline focus-visible:ring-2 focus-visible:ring-ring underline-offset-4 [&_svg]:size-4 [&_svg]:shrink-0"
                      >
                        {dir ? (
                          <Folder aria-hidden className="fill-current text-muted-foreground" />
                        ) : (
                          <FileIcon aria-hidden className="text-muted-foreground" />
                        )}
                        <span className="truncate" title={e.name}>
                          {e.name}
                        </span>
                      </GitLink>
                    </td>
                    <td className="px-4 text-muted-foreground">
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
                    <td className="w-28 whitespace-nowrap px-4 text-right text-meta text-muted-foreground">
                      <Ago at={c?.committer?.time} />
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        {last.data?.truncated && (
          <p className="border-t px-4 py-2 text-meta text-muted-foreground">
            {t("repo.scan_truncated")}
          </p>
        )}
      </Panel>
      {readme?.path ? (
        <Readme refName={refName} path={readme.path} write={write} />
      ) : (
        !path &&
        write && (
          <Panel className="flex flex-wrap items-center justify-between gap-3 px-4 py-3 text-body">
            <span className="text-muted-foreground">{t("repo.add_readme_body")}</span>
            <Button
              size="sm"
              variant="outline"
              render={<GitLink search={{ ref: refName, view: "new", path: undefined }} />}
            >
              <Plus aria-hidden />
              {t("repo.add_readme")}
            </Button>
          </Panel>
        )
      )}
    </>
  );
}

function Readme({ refName, path, write }: { refName: string; path: string; write: boolean }) {
  const { project } = useScope();
  const blob = useOpQuery<Out<"git_blobs.get">>("git_blobs.get", {
    project_id: project.id,
    ref: refName,
    path,
  });
  return (
    <Panel className="overflow-hidden">
      <div className="flex h-11 items-center gap-2 border-b px-4">
        <h2 className="flex min-w-0 flex-1 items-center gap-2 font-medium text-body [&_svg]:size-4 [&_svg]:text-muted-foreground">
          <FileText aria-hidden />
          <span className="truncate">{baseName(path)}</span>
        </h2>
        {write && (
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("repo.edit_file", { path })}
            title={t("repo.edit_file", { path })}
            render={<GitLink search={{ ref: refName, path, view: "edit" }} />}
          >
            <Pencil aria-hidden />
          </Button>
        )}
      </div>
      <div className="px-6 py-5 lg:px-8">
        {blob.isError ? (
          <QueryError error={blob.error} className="" />
        ) : blob.data?.encoding !== "utf-8" ? (
          <Skeleton className="h-24 w-full" />
        ) : isMarkdown(path) ? (
          <Markdown text={blob.data.content ?? ""} refName={refName} dir={dirName(path)} />
        ) : (
          <pre className="whitespace-pre-wrap font-mono text-mono">{blob.data.content}</pre>
        )}
      </div>
    </Panel>
  );
}

/**
 * Sanitized Markdown of a repo file: relative links open the repo page at that path (on the same ref), relative
 * images load through git_blobs.get as object URLs (revoked on change).
 */
export function Markdown({
  text,
  refName,
  dir = "",
}: {
  text: string;
  refName?: string;
  dir?: string;
}) {
  // null: it could not be rendered
  const [html, setHtml] = useState<string | null>();
  const href = useGitHref();
  const base = useBase();
  const router = useRouter();
  const api = useApi();
  const { project } = useScope();
  const box = useRef<HTMLDivElement>(null);
  useEffect(() => {
    let live = true;
    renderMarkdown(
      text,
      refName === undefined
        ? {}
        : {
            link: (h) => {
              const p = resolveRepoPath(dir, h);
              if (p === null) return null;
              const hash = h.includes("#") ? `#${h.split("#")[1]}` : "";
              // shortcut: a last segment with a dot is taken for a file, else a directory
              const file = /\.[^/]+$/.test(p);
              return (
                href({ ref: refName, path: p || undefined, view: file ? "blob" : undefined }) + hash
              );
            },
            image: (h) => resolveRepoPath(dir, h),
          },
    )
      .then((h) => live && setHtml(h))
      .catch(() => live && setHtml(null));
    return () => {
      live = false;
    };
  }, [text, refName, dir, href]);

  // relative images: their bytes through the Op (the session's auth), then an object URL
  useEffect(() => {
    if (!html || refName === undefined || !box.current) return;
    const urls: string[] = [];
    let live = true;
    for (const img of box.current.querySelectorAll<HTMLImageElement>("img[data-repo-path]")) {
      const path = img.dataset.repoPath ?? "";
      api
        .op<Out<"git_blobs.get">>("git_blobs.get", { project_id: project.id, ref: refName, path })
        .then((b) => {
          if (!live || typeof URL.createObjectURL !== "function") return;
          const type = IMAGE[extOf(path)] ?? "application/octet-stream";
          const u = URL.createObjectURL(new Blob([decode(b)], { type }));
          urls.push(u);
          img.src = u;
        })
        .catch(() => {});
    }
    return () => {
      live = false;
      for (const u of urls) URL.revokeObjectURL(u);
    };
  }, [html, refName, api, project.id]);

  if (html == null)
    return (
      <pre
        aria-busy={html === undefined || undefined}
        className="whitespace-pre-wrap font-mono text-mono"
      >
        {text}
      </pre>
    );
  return (
    // biome-ignore lint/a11y/noStaticElementInteractions lint/a11y/useKeyWithClickEvents: delegates link clicks (keyboard activation of a link fires click too)
    <div
      ref={box}
      data-testid="markdown"
      className="markdown max-w-none text-body leading-6"
      onClick={(e) => {
        const a = (e.target as HTMLElement).closest("a");
        const to = a?.getAttribute("href") ?? "";
        if (!a || !to.startsWith(`${base}/git`) || e.metaKey || e.ctrlKey || e.shiftKey) return;
        e.preventDefault();
        router.history.push(to);
      }}
      // biome-ignore lint/security/noDangerouslySetInnerHtml: sanitized by DOMPurify in renderMarkdown
      dangerouslySetInnerHTML={{ __html: html }}
    />
  );
}

// -- file ----------------------------------------------------------------------------------------------------------------

export function decode(blob: Out<"git_blobs.get">): Uint8Array<ArrayBuffer> | string {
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

export const textLines = (s: string) => {
  const ls = s.split("\n").map((l) => l.replace(/\r$/, ""));
  if (ls.length > 0 && ls[ls.length - 1] === "") ls.pop();
  return ls;
};

function BlobView({ refName, path, blame }: { refName: string; path: string; blame: boolean }) {
  const { project } = useScope();
  const go = useGo();
  const links = useForgeLinks();
  const onForge = links.file(refName, path);
  const { repo, refs } = useRepo();
  const info = refInfo(repo.data, refs.data?.refs, refName);
  const write = can(project, "scripts:write") && info.branch;
  const blob = useOpQuery<Out<"git_blobs.get">>(
    "git_blobs.get",
    { project_id: project.id, ref: refName, path },
    { retry: false },
  );
  const text = blob.data?.encoding === "utf-8" ? (blob.data.content ?? "") : null;
  const lines = useMemo(() => (text === null ? [] : textLines(text)), [text]);
  const large =
    text !== null && (text.length > MAX_RENDER_BYTES || lines.length > MAX_RENDER_LINES);
  const html = useHighlight(large ? null : text, path);
  const image = IMAGE[extOf(path)];
  const svg = image === "image/svg+xml";
  // an SVG opened as a top-level blob: document runs its scripts in this origin, so Raw/Download get plain text
  const raw = useObjectUrl(
    blob.data,
    image && !svg ? image : text !== null ? "text/plain;charset=utf-8" : "application/octet-stream",
  );
  const svgSrc = useObjectUrl(svg ? blob.data : undefined, "image/svg+xml");
  const imgSrc = svg ? svgSrc : raw;
  const md = isMarkdown(path) && text !== null;
  const [preview, setPreview] = useState(true);
  const [del, setDel] = useState(false);
  const loc = useLocation();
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
  const mode = blame ? "blame" : md && preview ? "preview" : "code";

  return (
    <>
      <Panel className="overflow-hidden">
        <LatestCommit refName={refName} path={path} />
      </Panel>
      <Panel className="overflow-hidden">
        <div className="flex min-h-11 flex-wrap items-center gap-x-3 gap-y-2 border-b px-3 py-1.5">
          {text !== null && (
            <SegmentedControl size="sm" aria-label={t("repo.view_mode")}>
              {md && (
                <SegmentedControlItem
                  aria-pressed={mode === "preview"}
                  data-pressed={mode === "preview" ? "" : undefined}
                  onClick={() =>
                    blame ? go({ ref: refName, path, view: "blob" }) : setPreview(true)
                  }
                >
                  {t("repo.preview")}
                </SegmentedControlItem>
              )}
              <SegmentedControlItem
                aria-pressed={mode === "code"}
                data-pressed={mode === "code" ? "" : undefined}
                onClick={() => {
                  setPreview(false);
                  if (blame) go({ ref: refName, path, view: "blob" });
                }}
              >
                {md ? t("repo.source") : t("repo.code")}
              </SegmentedControlItem>
              <SegmentedControlItem
                render={<GitLink search={{ ref: refName, path, view: "blame" }} />}
                aria-current={blame ? "page" : undefined}
              >
                {t("repo.blame")}
              </SegmentedControlItem>
            </SegmentedControl>
          )}
          <span className="text-meta text-muted-foreground tabular-nums">
            {text !== null && `${plural("repo.lines", lines.length)} · `}
            {formatSize(blob.data.size ?? 0)}
          </span>
          <div className="ms-auto flex flex-wrap items-center gap-1">
            {raw && (
              <Button
                size="sm"
                variant="outline"
                render={<a href={raw} target="_blank" rel="noreferrer" />}
              >
                {t("repo.raw")}
              </Button>
            )}
            {text !== null && (
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("repo.copy_raw")}
                title={t("repo.copy_raw")}
                onClick={() => copy(text)}
              >
                <Copy aria-hidden />
              </Button>
            )}
            {raw && (
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("repo.download")}
                title={t("repo.download")}
                render={<a href={raw} download={baseName(path)} />}
              >
                <Download aria-hidden />
              </Button>
            )}
            {write && text !== null && !large && (
              <Button
                size="icon-sm"
                variant="ghost"
                aria-label={t("repo.edit_file", { path })}
                title={t("repo.edit_file", { path })}
                render={<GitLink search={{ ref: refName, path, view: "edit" }} />}
              >
                <Pencil aria-hidden />
              </Button>
            )}
            <ActionMenu
              size="icon-sm"
              label={t("repo.more")}
              actions={[
                {
                  id: "history",
                  label: t("repo.history"),
                  icon: <History aria-hidden />,
                  onSelect: () => go({ ref: refName, path, view: "commits" }),
                },
                {
                  id: "permalink",
                  label: t("repo.copy_permalink"),
                  icon: <Link2 aria-hidden />,
                  onSelect: () =>
                    copy(
                      `${globalThis.location?.origin ?? ""}${globalThis.location?.pathname ?? ""}?${new URLSearchParams(
                        { ref: info.head ?? refName, path, view: "blob" },
                      )}`,
                    ),
                },
                !!onForge && {
                  id: "forge",
                  label: t("forge.view_on", { forge: links.forge }),
                  icon: <ExternalLink aria-hidden />,
                  href: onForge,
                  newTab: true,
                },
                !!onForge && {
                  id: "forge-link",
                  label: t("forge.copy_link", { forge: links.forge }),
                  icon: <Link2 aria-hidden />,
                  onSelect: () => copy(onForge),
                },
                text !== null && {
                  id: "raw",
                  label: t("repo.copy_raw"),
                  icon: <Copy aria-hidden />,
                  onSelect: () => copy(text),
                },
                write && {
                  id: "delete",
                  label: t("repo.delete_file"),
                  icon: <Trash2 aria-hidden />,
                  destructive: true,
                  confirm: "dialog",
                  onSelect: () => setDel(true),
                },
              ]}
            />
          </div>
        </div>
        {image && imgSrc ? (
          <div className="flex justify-center bg-[repeating-conic-gradient(var(--color-muted)_0_25%,transparent_0_50%)] bg-size-[16px_16px] p-6">
            <img src={imgSrc} alt={path} className="max-h-[70vh] max-w-full" />
          </div>
        ) : text === null ? (
          <FileNote>{t("repo.binary")}</FileNote>
        ) : large ? (
          <FileNote>{t("repo.too_large_view")}</FileNote>
        ) : mode === "preview" ? (
          <div className="px-6 py-5 lg:px-8">
            <Markdown text={text} refName={refName} dir={dirName(path)} />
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
      </Panel>
      {del && <DeleteDialog refName={refName} path={path} onClose={() => setDel(false)} />}
    </>
  );
}

function FileNote({ children }: { children: ReactNode }) {
  return <p className="px-4 py-10 text-center text-body text-muted-foreground">{children}</p>;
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
        <p className="border-b px-4 py-2 text-meta text-muted-foreground">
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
              <span className="w-20 shrink-0 text-[11px]">
                <Ago at={c?.committer?.time} />
              </span>
              <AuthorAvatar name={c?.author?.name} className="size-4 text-[8px]" />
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
