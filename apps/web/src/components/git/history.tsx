// History of the repo page (08 §13): the commit list (per ref and per path), a commit with its diff per file
// (unified or split), and compare (base...head: the commits head adds, the tree diff, "Create deploy request").
import { useInfiniteQuery } from "@tanstack/react-query";
import {
  ArrowLeft,
  ChevronDown,
  ChevronRight,
  Code2,
  ExternalLink,
  GitPullRequestArrow,
} from "lucide-react";
import { useState } from "react";
import { useForgeLinks } from "@/components/forges/source-banner";
import { Panel } from "@/components/page";
import { EnvLink, useScope } from "@/components/scripts/parts";
import { QueryError } from "@/components/states";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { SegmentedControl, SegmentedControlItem } from "@/components/ui/segmented-control";
import { Skeleton } from "@/components/ui/skeleton";
import { useApi, useOpQuery } from "@/lib/api";
import { formatAgo, formatNumber, locale, t } from "@/lib/i18n";
import { type Out, shortSha } from "@/lib/scripts";
import { can } from "@/lib/session";
import { errorMessage, toast } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { EmptyRepo, RefSwitcher } from "./browser";
import {
  AuthorAvatar,
  type Commit,
  copy,
  GitLink,
  type GitSearch,
  notFound,
  plural,
  subject,
  useGo,
  useRepo,
} from "./shared";

const dayFormat = new Intl.DateTimeFormat(locale, { dateStyle: "medium" });
const dayOf = (iso?: string) => (iso ? dayFormat.format(new Date(iso)) : "");

export function CommitList({
  refName,
  path,
  until,
  label,
}: {
  refName: string;
  path: string;
  /** compare: stop at the base */
  until?: string;
  label?: string;
}) {
  const { project } = useScope();
  const api = useApi();
  const input = {
    project_id: project.id,
    ref: refName,
    path: path || undefined,
    until,
    limit: 50,
  };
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
  if (commits.length === 0)
    return (
      <EmptyRepo
        title={t("repo.no_commits")}
        body={until ? t("repo.compare_same") : t("repo.no_commits_body")}
      />
    );

  const days: [string, Commit[]][] = [];
  for (const c of commits) {
    const d = dayOf(c.committer?.time);
    const lastDay = days[days.length - 1];
    if (lastDay?.[0] === d) lastDay[1].push(c);
    else days.push([d, [c]]);
  }

  return (
    <section
      aria-label={label ?? (path ? t("repo.history_of", { path }) : t("repo.commit_list"))}
      className="flex flex-col gap-4"
    >
      {days.map(([day, cs]) => (
        // keyed by its first commit: history is not time-ordered (rebases, clock skew), so a day can recur
        <div key={cs[0]?.sha ?? day} className="flex flex-col gap-2">
          <h2 className="flex items-center gap-2 font-medium text-meta text-muted-foreground">
            <span aria-hidden className="size-2 rounded-full border border-muted-foreground" />
            {t("repo.commits_on", { date: day })}
          </h2>
          <Panel className="overflow-hidden">
            <ul className="divide-y">
              {cs.map((c) => (
                <li
                  key={c.sha}
                  className="flex min-h-12 items-center gap-3 px-4 py-2 hover:bg-muted/40"
                >
                  <div className="flex min-w-0 flex-1 flex-col gap-0.5">
                    <GitLink
                      title={subject(c)}
                      search={{ ref: refName, sha: c.sha, view: "commit" }}
                      className="truncate font-medium text-body underline-offset-4 hover:underline"
                    >
                      {subject(c)}
                    </GitLink>
                    <span className="flex min-w-0 items-center gap-1.5 text-meta text-muted-foreground">
                      <AuthorAvatar name={c.author?.name} className="size-4 text-[8px]" />
                      <span className="truncate">
                        {t("repo.committed_by", {
                          name: c.author?.name ?? "",
                          ago: c.committer?.time ? formatAgo(c.committer.time) : "",
                        })}
                      </span>
                    </span>
                  </div>
                  <Button
                    size="xs"
                    variant="outline"
                    className="font-mono font-normal"
                    aria-label={t("repo.copy_sha", { sha: c.sha ?? "" })}
                    tooltip={t("repo.copy_sha", { sha: c.sha ?? "" })}
                    onClick={() => copy(c.sha ?? "")}
                  >
                    {shortSha(c.sha)}
                  </Button>
                  <Button
                    size="icon-xs"
                    variant="ghost"
                    aria-label={t("repo.browse_at", { sha: shortSha(c.sha) })}
                    title={t("repo.browse_at", { sha: shortSha(c.sha) })}
                    render={<GitLink search={{ ref: c.sha }} />}
                  >
                    <Code2 aria-hidden />
                  </Button>
                </li>
              ))}
            </ul>
          </Panel>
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

export type DiffLayout = "split" | "unified";

/** Unified / split switch kept in the URL (`diff=`). */
function LayoutSwitch({ layout, search }: { layout: DiffLayout; search: GitSearch }) {
  return (
    <SegmentedControl size="sm" aria-label={t("repo.diff_layout")}>
      {(["unified", "split"] as const).map((l) => (
        <SegmentedControlItem
          key={l}
          render={<GitLink search={{ ...search, diff: l }} />}
          aria-current={layout === l ? "page" : undefined}
        >
          {t(`repo.diff_${l}`)}
        </SegmentedControlItem>
      ))}
    </SegmentedControl>
  );
}

export function CommitView({
  sha,
  base,
  refName,
  layout = "unified",
}: {
  sha: string;
  base?: string;
  refName: string;
  layout?: DiffLayout;
}) {
  const { project } = useScope();
  const links = useForgeLinks();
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
  const { commit } = q.data;
  const [title, ...rest] = (commit?.message ?? "").split("\n");
  const body = rest.join("\n").trim();
  const parents = commit?.parents ?? [];

  return (
    <div className="flex flex-col gap-4">
      <Panel className="overflow-hidden">
        <div className="flex flex-col gap-2 px-4 py-3">
          <h2 className="break-words font-semibold text-title">{title}</h2>
          {body && (
            <pre className="whitespace-pre-wrap font-sans text-body text-muted-foreground">
              {body}
            </pre>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-x-4 gap-y-1 border-t bg-muted/60 px-4 py-2 text-meta text-muted-foreground">
          <span className="flex items-center gap-2">
            <AuthorAvatar name={commit?.author?.name} />
            <span>
              {t("repo.authored", {
                name: commit?.author?.name ?? "",
                ago: commit?.committer?.time ? formatAgo(commit.committer.time) : "",
              })}
            </span>
          </span>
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
          {links.commit(commit?.sha) && (
            <a
              href={links.commit(commit?.sha) ?? undefined}
              target="_blank"
              rel="noreferrer"
              className="inline-flex items-center gap-1 underline-offset-4 hover:underline"
            >
              {t("forge.view_on", { forge: links.forge })}
              <ExternalLink aria-hidden className="size-3" />
            </a>
          )}
          <button
            type="button"
            className="rounded-sm font-mono outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
            title={t("repo.copy_sha", { sha: commit?.sha ?? "" })}
            onClick={() => copy(commit?.sha ?? "")}
          >
            {commit?.sha}
          </button>
          <GitLink
            search={{ ref: commit?.sha }}
            className="ms-auto font-medium text-foreground underline-offset-4 hover:underline"
          >
            {t("repo.browse_at", { sha: shortSha(commit?.sha) })}
          </GitLink>
        </div>
      </Panel>
      <DiffFiles
        data={q.data}
        layout={layout}
        search={{ ref: refName, sha, base, view: "commit" }}
        viewAt={commit?.sha ?? sha}
      />
    </div>
  );
}

const DIFF_FILE_LINES = 500;
const DIFF_TOTAL_LINES = 2000;

/** The files of a diff (also the UI Kit history, which has no layout switch: no `search`). */
export function DiffFiles({
  data,
  layout,
  search,
  viewAt,
}: {
  data: Out<"git_commits.get">;
  layout: DiffLayout;
  search?: GitSearch;
  viewAt: string;
}) {
  const files = data.files ?? [];
  let shown = 0;
  return (
    <>
      <div className="flex flex-wrap items-center gap-3">
        <p className="text-body">
          {plural("repo.files_changed", files.length)}{" "}
          <span className="font-mono text-mono text-success-foreground">
            +{formatNumber(data.additions ?? 0)}
          </span>{" "}
          <span className="font-mono text-mono text-destructive-foreground">
            −{formatNumber(data.deletions ?? 0)}
          </span>
        </p>
        {search && (
          <div className="ms-auto">
            <LayoutSwitch layout={layout} search={search} />
          </div>
        )}
      </div>
      {data.truncated && (
        <p className="text-body text-muted-foreground">{t("repo.files_truncated")}</p>
      )}
      {files.length === 0 && (
        <p className="text-body text-muted-foreground">{t("repo.no_changes")}</p>
      )}
      {files.map((f) => {
        // big diffs start collapsed so a wide commit does not put 100k rows on the page
        const n = (f.additions ?? 0) + (f.deletions ?? 0);
        shown += n;
        return (
          <FileDiff
            key={f.path}
            file={f}
            commitSha={viewAt}
            layout={layout}
            big={n > DIFF_FILE_LINES || shown > DIFF_TOTAL_LINES}
          />
        );
      })}
    </>
  );
}

type DiffFile = NonNullable<Out<"git_commits.get">["files"]>[number];
type Hunk = NonNullable<DiffFile["hunks"]>[number];

const STATUS_TONE = { added: "success", removed: "error", modified: "info" } as const;

function FileDiff({
  file,
  commitSha,
  big,
  layout,
}: {
  file: DiffFile;
  commitSha: string;
  big: boolean;
  layout: DiffLayout;
}) {
  const [open, setOpen] = useState(!big);
  const path = file.path ?? "";
  const status = file.status ?? "modified";
  return (
    <Panel className="overflow-hidden">
      <div className="flex min-h-10 flex-wrap items-center gap-2 border-b bg-muted/60 px-2 py-1">
        <Button
          size="icon-xs"
          variant="ghost"
          aria-expanded={open}
          aria-label={open ? t("repo.collapse", { path }) : t("repo.expand", { path })}
          onClick={() => setOpen(!open)}
        >
          {open ? <ChevronDown aria-hidden /> : <ChevronRight aria-hidden />}
        </Button>
        <span className="min-w-0 flex-1 break-all font-mono text-mono">{path}</span>
        <Badge variant={STATUS_TONE[status]} size="sm">
          {t(`repo.status_${status}`)}
        </Badge>
        <span className="font-mono text-mono tabular-nums">
          <span className="text-success-foreground">+{file.additions ?? 0}</span>{" "}
          <span className="text-destructive-foreground">−{file.deletions ?? 0}</span>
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
          <p className="px-4 py-3 text-body text-muted-foreground">{t("repo.binary_diff")}</p>
        ) : file.too_large ? (
          <p className="px-4 py-3 text-body text-muted-foreground">{t("repo.too_large")}</p>
        ) : (
          <div className="overflow-x-auto font-mono text-mono leading-5">
            <table
              aria-label={t("repo.diff_of", { path })}
              className={cn("w-full border-collapse", layout === "split" && "table-fixed")}
            >
              {layout === "split" && (
                <colgroup>
                  <col className="w-12" />
                  <col />
                  <col className="w-12" />
                  <col />
                </colgroup>
              )}
              <tbody>
                {(file.hunks ?? []).map((h) =>
                  layout === "split" ? (
                    <SplitHunk key={`${h.old_start}-${h.new_start}`} hunk={h} />
                  ) : (
                    <UnifiedHunk key={`${h.old_start}-${h.new_start}`} hunk={h} />
                  ),
                )}
              </tbody>
            </table>
          </div>
        ))}
    </Panel>
  );
}

const NUM = "w-12 select-none px-2 text-right align-top text-muted-foreground tabular-nums";

function HunkHeader({ hunk, cols }: { hunk: Hunk; cols: number }) {
  return (
    <tr className="bg-info/8 text-muted-foreground">
      <td colSpan={cols} className="px-3 py-0.5">
        @@ -{hunk.old_start},{hunk.old_lines} +{hunk.new_start},{hunk.new_lines} @@
      </td>
    </tr>
  );
}

function Marker({ k }: { k: string }) {
  return (
    <>
      <span aria-hidden className="inline-block w-4 select-none text-muted-foreground">
        {k === " " ? "" : k === "-" ? "−" : k}
      </span>
      <span className="sr-only">
        {k === "+" ? `${t("repo.line_added")} ` : k === "-" ? `${t("repo.line_removed")} ` : ""}
      </span>
    </>
  );
}

function UnifiedHunk({ hunk }: { hunk: Hunk }) {
  let o = hunk.old_start ?? 1;
  let n = hunk.new_start ?? 1;
  return (
    <>
      <HunkHeader hunk={hunk} cols={3} />
      {(hunk.lines ?? []).map((l, i) => {
        const k = l[0];
        const row = k === "+" ? [null, n++] : k === "-" ? [o++, null] : [o++, n++];
        return (
          <tr
            // biome-ignore lint/suspicious/noArrayIndexKey: hunk lines are positional
            key={i}
            className={cn(k === "+" && "bg-success/10", k === "-" && "bg-destructive/10")}
          >
            <td className={NUM}>{row[0]}</td>
            <td className={NUM}>{row[1]}</td>
            <td className="whitespace-pre pr-4">
              <Marker k={k} />
              {l.slice(1)}
            </td>
          </tr>
        );
      })}
    </>
  );
}

interface Side {
  n: number;
  text: string;
  kind: "-" | "+" | " ";
}

/** Hunk lines as side-by-side rows: context on both sides, a run of removals paired with the additions after it. */
export function splitRows(hunk: Hunk): [Side | null, Side | null][] {
  const rows: [Side | null, Side | null][] = [];
  let o = hunk.old_start ?? 1;
  let n = hunk.new_start ?? 1;
  const lines = hunk.lines ?? [];
  let i = 0;
  while (i < lines.length) {
    const k = lines[i][0];
    if (k !== "-" && k !== "+") {
      rows.push([
        { n: o++, text: lines[i].slice(1), kind: " " },
        { n: n++, text: lines[i].slice(1), kind: " " },
      ]);
      i++;
      continue;
    }
    const del: Side[] = [];
    const add: Side[] = [];
    while (i < lines.length && lines[i][0] === "-")
      del.push({ n: o++, text: lines[i++].slice(1), kind: "-" });
    while (i < lines.length && lines[i][0] === "+")
      add.push({ n: n++, text: lines[i++].slice(1), kind: "+" });
    for (let j = 0; j < Math.max(del.length, add.length); j++)
      rows.push([del[j] ?? null, add[j] ?? null]);
  }
  return rows;
}

function SplitCell({ side }: { side: Side | null }) {
  const tone = side?.kind === "+" ? "bg-success/10" : side?.kind === "-" ? "bg-destructive/10" : "";
  return (
    <>
      <td className={cn(NUM, tone || (!side && "bg-muted/40"))}>{side?.n}</td>
      <td
        className={cn(
          "whitespace-pre-wrap pr-3 [overflow-wrap:anywhere]",
          tone || (!side && "bg-muted/40"),
        )}
      >
        {side && (
          <>
            <Marker k={side.kind} />
            {side.text}
          </>
        )}
      </td>
    </>
  );
}

function SplitHunk({ hunk }: { hunk: Hunk }) {
  return (
    <>
      <HunkHeader hunk={hunk} cols={4} />
      {splitRows(hunk).map(([l, r], i) => (
        // biome-ignore lint/suspicious/noArrayIndexKey: rows are positional
        <tr key={i}>
          <SplitCell side={l} />
          <SplitCell side={r} />
        </tr>
      ))}
    </>
  );
}

// -- compare ---------------------------------------------------------------------------------------------------------

export function CompareView({
  base,
  head,
  layout = "unified",
}: {
  base: string;
  head: string;
  layout?: DiffLayout;
}) {
  const { project } = useScope();
  const go = useGo();
  const api = useApi();
  const { repo, refs } = useRepo();
  const allRefs = refs.data?.refs ?? [];
  const diff = useOpQuery<Out<"git_commits.get">>(
    "git_commits.get",
    { project_id: project.id, sha: head, base },
    { retry: false },
  );
  // "Create deploy request": promote head into the env whose branch is the base (03 §21.4 promotion)
  const env = repo.data?.envs?.find((e) => e.branch === base);
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState<Out<"git_branches.promote"> | null>(null);

  async function promote() {
    if (!env?.env_id) return;
    setBusy(true);
    try {
      const r = await api.op<Out<"git_branches.promote">>("git_branches.promote", {
        env_id: env.env_id,
        from: head,
        message: t("repo.promote_message", { head, base }),
      });
      setResult(r);
      if (toast.pullRequest(r.forge)) return;
      if (r.status === "ok")
        toast.success(
          r.deploy_request_id
            ? t("repo.request_opened")
            : t("repo.promoted", { env: env.slug ?? "" }),
          (r.messages ?? []).join("\n"),
        );
      else toast.error(new Error(r.reason ?? t("error.unknown")));
    } catch (e) {
      toast.error(e);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="flex flex-col gap-4">
      <Panel className="flex flex-wrap items-center gap-2 px-3 py-2">
        <RefSwitcher
          label={t("repo.compare_base")}
          value={base}
          refs={allRefs}
          defaultBranch={repo.data?.default_branch}
          onChange={(b) => go({ view: "compare", base: b, head, diff: layout })}
        />
        <ArrowLeft aria-hidden className="size-4 text-muted-foreground" />
        <RefSwitcher
          label={t("repo.compare_head")}
          value={head}
          refs={allRefs}
          defaultBranch={repo.data?.default_branch}
          onChange={(h) => go({ view: "compare", base, head: h, diff: layout })}
        />
        <span className="text-meta text-muted-foreground">{t("repo.compare_hint")}</span>
        {env && can(project, "scripts:deploy") && base !== head && (
          <Button className="ms-auto" loading={busy} onClick={() => void promote()}>
            <GitPullRequestArrow aria-hidden />
            {env.protected
              ? t("repo.create_request")
              : t("repo.promote_to", { env: env.slug ?? "" })}
          </Button>
        )}
      </Panel>
      {result?.deploy_request_id && (
        <p role="status" className="text-body">
          {t("repo.request_opened")}{" "}
          <EnvLink to={`/deploy-requests/${result.deploy_request_id}`} className="underline">
            {t("repo.open_request")}
          </EnvLink>
        </p>
      )}
      {base === head ? (
        <EmptyRepo title={t("repo.compare_pick")} body={t("repo.compare_pick_body")} />
      ) : diff.isError ? (
        notFound(diff.error) ? (
          <EmptyRepo title={t("repo.not_found")} body={errorMessage(diff.error)} />
        ) : (
          <QueryError error={diff.error} retry={() => diff.refetch()} />
        )
      ) : !diff.data ? (
        <Skeleton className="h-64 w-full" />
      ) : (
        <>
          <h2 className="text-section">{t("repo.compare_commits")}</h2>
          <CommitList refName={head} path="" until={base} label={t("repo.compare_commits")} />
          <DiffFiles
            data={diff.data}
            layout={layout}
            search={{ view: "compare", base, head }}
            viewAt={diff.data.commit?.sha ?? head}
          />
        </>
      )}
    </div>
  );
}
