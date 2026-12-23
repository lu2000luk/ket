// The repository page's line about its primary repository on a forge (14 §8): where it is, when Ket last followed it,
// the open pull requests; and the links from a file, folder or commit to its page there.
import { ExternalLink, GitPullRequest, RefreshCw, TriangleAlert } from "lucide-react";
import { kindLabel } from "@/components/kind-label";
import { EnvLink, useScope } from "@/components/scripts/parts";
import { Alert, AlertDescription } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Menu, MenuLinkItem, MenuPopup, MenuTrigger } from "@/components/ui/menu";
import { useOpQuery } from "@/lib/api";
import { forgeBranch, forgeCommitUrl, forgeFileUrl, type GitSource } from "@/lib/forges";
import { formatNumber, t } from "@/lib/i18n";
import type { Out } from "@/lib/scripts";
import { can } from "@/lib/session";
import { useMove } from "./move";
import { RepoLink, SyncState, useSourceSync } from "./source-card";

/** The project's git source while the forge holds the primary repository, else null. */
export function useForgeSource(): GitSource | null {
  const { project } = useScope();
  const q = useOpQuery<Out<"git_source.get">>("git_source.get", { project_id: project.id });
  const s = q.data?.source;
  return s?.mode === "forge" ? s : null;
}

/** Whether the page knows if it shows the banner: what is below stays unseen until then, so it never moves down. */
export function useSourceReady(): boolean {
  const { project } = useScope();
  const input = { project_id: project.id };
  const source = useOpQuery("git_source.get", input);
  const move = useOpQuery("git_source.migration_status", input);
  // the button of the open pull requests may wrap the banner to one more line
  const pulls = useOpenPulls();
  return !source.isPending && !move.isPending && !pulls.isLoading;
}

function useOpenPulls() {
  const { project } = useScope();
  const source = useForgeSource();
  return useOpQuery<Out<"forge_pull_requests.list">>(
    "forge_pull_requests.list",
    { project_id: project.id, state: "open", limit: 50 },
    { enabled: !!source },
  );
}

/** Whether the forge lets nobody push to the branch behind `local`, as far as the credentials show. */
export function useForgeBranch(local: string) {
  const { org, project } = useScope();
  const source = useForgeSource();
  const name = forgeBranch(source, local);
  const q = useOpQuery<Out<"forges.branches">>(
    "forges.branches",
    {
      org_id: org.id,
      project_id: project.id,
      id: source?.integration_id,
      repository: source?.repository,
      limit: 200,
    },
    { enabled: !!source && !!name && can(project, "integrations:read"), staleTime: 60_000 },
  );
  return {
    source,
    name,
    protected: !!name && !!q.data?.branches?.find((b) => b.name === name)?.protected,
    forge: kindLabel("forge", source?.kind ?? ""),
  };
}

/** Links of file or folder `path` at branch `local`, and of commit `sha`. */
export function useForgeLinks() {
  const source = useForgeSource();
  return {
    forge: kindLabel("forge", source?.kind ?? ""),
    file: (local: string, path: string, dir = false) => {
      const branch = forgeBranch(source, local);
      return source && branch ? forgeFileUrl(source, branch, path, dir) : null;
    },
    commit: (sha: string | null | undefined) =>
      source && sha ? forgeCommitUrl(source, sha) : null,
  };
}

export function SourceBanner() {
  const { project } = useScope();
  const source = useForgeSource();
  const sync = useSourceSync();
  const { live } = useMove();
  const pulls = useOpenPulls();
  if (live)
    return (
      <Alert variant="info">
        <RefreshCw aria-hidden />
        <AlertDescription className="flex flex-wrap items-center gap-x-3 gap-y-1">
          {t("move.frozen")}
          <EnvLink to="/settings/git" className="text-foreground underline underline-offset-4">
            {t("move.progress")}
          </EnvLink>
        </AlertDescription>
      </Alert>
    );
  if (!source) return null;
  const open = pulls.data?.pull_requests ?? [];
  const failed = source.branches?.filter((b) => b.error).length ?? 0;
  const why = source.last_error ?? (failed ? t("forge.sync_refused", { n: failed }) : null);
  return (
    <section
      aria-label={t("forge.primary")}
      className="flex min-h-11 flex-wrap items-center gap-x-4 gap-y-2 rounded-xl border bg-card px-3 py-2 text-body"
    >
      <span className="flex min-w-0 items-center gap-2">
        <span className="text-muted-foreground">{t("forge.primary")}</span>
        <RepoLink source={source} />
      </span>
      <SyncState source={source} />
      <span className="ms-auto flex items-center gap-1">
        {open.length > 0 && (
          <Menu>
            <MenuTrigger render={<Button size="sm" variant="ghost" />}>
              <GitPullRequest aria-hidden />
              {t(open.length === 1 ? "forge.open_prs_one" : "forge.open_prs", {
                n: `${formatNumber(open.length)}${pulls.data?.next ? "+" : ""}`,
              })}
            </MenuTrigger>
            <MenuPopup align="end" className="max-w-96">
              {open.slice(0, 8).map((p) => (
                <MenuLinkItem
                  key={p.id}
                  render={
                    <a href={p.url ?? source.web_url ?? "#"} target="_blank" rel="noreferrer" />
                  }
                >
                  <span className="shrink-0 text-muted-foreground tabular-nums">#{p.number}</span>
                  <span className="min-w-0 truncate">{p.title ?? p.source_branch}</span>
                  <ExternalLink aria-hidden className="ms-auto" />
                </MenuLinkItem>
              ))}
            </MenuPopup>
          </Menu>
        )}
        {can(project, "scripts:deploy") && (
          <Button
            size="icon-sm"
            variant="ghost"
            aria-label={t("forge.sync")}
            title={t("forge.sync")}
            loading={sync.isPending}
            onClick={sync.run}
          >
            <RefreshCw aria-hidden />
          </Button>
        )}
      </span>
      {why && (
        <span className="flex basis-full items-start gap-1.5 text-destructive-foreground text-meta">
          <TriangleAlert aria-hidden className="mt-0.5 size-3.5 shrink-0" />
          <span className="min-w-0 break-words">{why}</span>
        </span>
      )}
    </section>
  );
}
