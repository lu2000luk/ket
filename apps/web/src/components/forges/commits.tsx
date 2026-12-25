// What a forge knows of a release (14 §5): its notes and commits on the release's page, and on an issue the commits of
// that release that touched the files in its stack.
import type { Schemas } from "@ket/api";
import { ExternalLink } from "lucide-react";
import { AsideSection } from "@/components/detail";
import { useMarkdown } from "@/components/git/highlight";
import { Panel, Section } from "@/components/page";
import { useScope } from "@/components/scripts/parts";
import { Ago } from "@/components/settings/kit";
import { ListSkeleton, QueryError } from "@/components/states";
import { type ActionList, ContextMenu, copyAction } from "@/components/ui/action-menu";
import { Button } from "@/components/ui/button";
import { Tip } from "@/components/ui/tooltip";
import type { IssueDetail, Release } from "@/lib/crashes";
import { useOpPages } from "@/lib/data";
import { formatNumber, t } from "@/lib/i18n";
import { shortSha } from "@/lib/scripts";

type Commit = NonNullable<Schemas["ReleasesCommitsOutput"]["commits"]>[number];

/** A commit id, linking to its page when the forge has one. */
function Sha({ commit }: { commit: Pick<Commit, "sha" | "url"> }) {
  const cls = "shrink-0 font-mono text-mono text-muted-foreground";
  return commit.url ? (
    <a
      href={commit.url}
      target="_blank"
      rel="noreferrer"
      className={`${cls} rounded-sm underline-offset-4 outline-none hover:text-foreground hover:underline focus-visible:ring-2 focus-visible:ring-ring`}
    >
      {shortSha(commit.sha)}
    </a>
  ) : (
    <span className={cls}>{shortSha(commit.sha)}</span>
  );
}

const commitActions = (c: Commit): ActionList => [
  !!c.url && {
    id: "open",
    label: t("forge.commit_link"),
    icon: <ExternalLink aria-hidden />,
    href: c.url,
    newTab: true,
  },
  !!c.sha && copyAction("copy-commit", t("menu.copy_commit"), c.sha),
  !!c.url && copyAction("copy-link", t("menu.copy_link"), c.url),
  !!c.message && copyAction("copy-message", t("rel.copy_message"), c.message),
];

const firstLine = (c: Commit) => c.message?.split("\n")[0] || shortSha(c.sha);

export function ReleaseNotes({ release }: { release: Release }) {
  const text = release.notes?.trim() ?? "";
  const html = useMarkdown(text, { links: true });
  if (!text) return null;
  return (
    <Section
      title={t("rel.notes")}
      actions={
        release.external_url && (
          <Button
            size="sm"
            variant="outline"
            render={<a href={release.external_url} target="_blank" rel="noreferrer" />}
          >
            {t("rel.open_release")}
            <ExternalLink aria-hidden />
          </Button>
        )
      }
    >
      <Panel className="max-h-96 overflow-auto p-4">
        {html == null ? (
          <p className="whitespace-pre-wrap text-body">{text}</p>
        ) : (
          <div
            className="markdown max-w-none text-body"
            // biome-ignore lint/security/noDangerouslySetInnerHtml: sanitized by DOMPurify in renderMarkdown
            dangerouslySetInnerHTML={{ __html: html }}
          />
        )}
      </Panel>
    </Section>
  );
}

export function ReleaseCommits({ version }: { version: string }) {
  const { project } = useScope();
  const q = useOpPages<Schemas["ReleasesCommitsOutput"]>("releases.commits", {
    project_id: project.id,
    version,
    limit: 20,
  });
  const commits = q.data?.pages.flatMap((p) => p.commits ?? []) ?? [];
  if (q.isPending)
    return (
      <Section title={t("rel.commits")}>
        <ListSkeleton rows={4} />
      </Section>
    );
  if (q.isError && !q.data)
    return <QueryError error={q.error} retry={() => q.refetch()} className="" />;
  return (
    <Section title={t("rel.commits")}>
      {commits.length === 0 ? (
        <p className="text-body text-muted-foreground">{t("rel.commits_none")}</p>
      ) : (
        <Panel className="overflow-hidden">
          <ul aria-label={t("rel.commits")}>
            {commits.map((c) => (
              <ContextMenu
                actions={commitActions(c)}
                render={<li />}
                key={c.sha}
                className="flex min-h-10 min-w-0 items-center gap-3 border-b px-3 py-1.5 text-body last:border-b-0"
              >
                <Sha commit={c} />
                <span className="min-w-0 flex-1 truncate" title={c.message ?? undefined}>
                  {firstLine(c)}
                </span>
                {(c.files ?? []).length > 0 && (
                  <Tip label={(c.files ?? []).slice(0, 12).join("\n")}>
                    <span className="shrink-0 text-meta text-muted-foreground tabular-nums max-sm:hidden">
                      {t(c.files?.length === 1 ? "rel.commit_files_one" : "rel.commit_files", {
                        n: formatNumber(c.files?.length ?? 0),
                      })}
                    </span>
                  </Tip>
                )}
                <span className="w-32 shrink-0 truncate text-meta text-muted-foreground max-md:hidden">
                  {c.author_name}
                </span>
                <Ago
                  at={c.authored_at}
                  className="w-20 shrink-0 text-end text-meta text-muted-foreground"
                />
              </ContextMenu>
            ))}
          </ul>
          {q.hasNextPage && (
            <div className="border-t p-2">
              <Button
                size="sm"
                variant="ghost"
                loading={q.isFetchingNextPage}
                onClick={() => void q.fetchNextPage()}
              >
                {t("rel.commits_more")}
              </Button>
            </div>
          )}
        </Panel>
      )}
      {!q.hasNextPage && q.data?.pages[0]?.truncated && (
        <p className="text-meta text-muted-foreground">{t("rel.commits_truncated")}</p>
      )}
    </Section>
  );
}

export function SuspectCommits({ suspects }: { suspects: IssueDetail["suspect_commits"] }) {
  const commits = suspects?.commits ?? [];
  if (commits.length === 0) return null;
  return (
    <AsideSection title={t("rel.suspects")}>
      <ul className="flex flex-col gap-3 text-body">
        {commits.map((c) => (
          <ContextMenu
            actions={commitActions(c)}
            render={<li />}
            key={c.sha}
            className="flex min-w-0 flex-col gap-0.5"
          >
            <span className="truncate" title={c.message ?? undefined}>
              {firstLine(c)}
            </span>
            <span className="flex min-w-0 items-center gap-2 text-meta text-muted-foreground">
              <Sha commit={c} />
              <span className="min-w-0 truncate">{c.author_name}</span>
              <Ago at={c.authored_at} />
            </span>
            {(c.files ?? []).length > 0 && (
              <span
                className="truncate font-mono text-mono text-muted-foreground"
                title={(c.files ?? []).join("\n")}
              >
                {t("rel.suspect_files", { files: (c.files ?? []).join(", ") })}
              </span>
            )}
          </ContextMenu>
        ))}
      </ul>
    </AsideSection>
  );
}
