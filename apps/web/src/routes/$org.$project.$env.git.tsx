// /git (08 §13): the project's git repository as a GitHub-style repository page, editable in place. State lives in
// the URL: `ref`, `path`, `view` (tree, blob, blame, edit, new, upload, commits, commit, branches, tags, compare),
// `sha` and `base` of a commit view, `base`/`head` of compare, `diff` (unified/split) and `#L12-L20` line links.
import { createFileRoute, Link } from "@tanstack/react-router";
import { ChevronDown, Copy, Settings2, Terminal } from "lucide-react";
import { parseGitSearch, RepoBrowser } from "@/components/git/browser";
import { copy, useRepo } from "@/components/git/shared";
import { Page, PageHeader, useBase } from "@/components/scripts/parts";
import { NoAccess } from "@/components/states";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Popover, PopoverPopup, PopoverTitle, PopoverTrigger } from "@/components/ui/popover";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/git")({
  validateSearch: parseGitSearch,
  component: GitPage,
});

function GitPage() {
  const { org, project } = Route.useRouteContext();
  const search = Route.useSearch();
  const base = useBase();
  if (!can(project, "scripts:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={
          <span className="flex min-w-0 items-center gap-1.5">
            <span className="text-muted-foreground">{org.slug}</span>
            <span aria-hidden className="text-muted-foreground">
              /
            </span>
            <span className="truncate">{project.slug}</span>
          </span>
        }
        description={t("repo.description")}
        actions={
          <>
            {can(project, "scripts:admin") && (
              <Button variant="ghost" render={<Link to={`${base}/settings/git` as "/"} />}>
                <Settings2 aria-hidden />
                {t("repo.settings")}
              </Button>
            )}
            <CloneButton />
          </>
        }
      />
      <RepoBrowser search={search} />
    </Page>
  );
}

/** GitHub's "Code" button: the HTTPS clone URL with copy, and how git authenticates (03 §21.5). */
function CloneButton() {
  const { repo } = useRepo();
  const url = `${globalThis.location?.origin ?? ""}${repo.data?.clone_path ?? ""}`;
  return (
    <Popover>
      <PopoverTrigger render={<Button variant="outline" disabled={!repo.data?.clone_path} />}>
        <Terminal aria-hidden />
        {t("repo.clone")}
        <ChevronDown aria-hidden className="size-3.5" />
      </PopoverTrigger>
      <PopoverPopup align="end" className="w-[min(420px,calc(100vw-2rem))]">
        <div className="flex flex-col gap-2">
          <PopoverTitle className="text-section">{t("repo.clone_https")}</PopoverTitle>
          <div className="flex items-center gap-2">
            <Input readOnly value={url} aria-label={t("repo.clone_url")} className="font-mono" />
            <Button
              size="icon"
              variant="outline"
              aria-label={t("repo.copy_clone")}
              title={t("repo.copy_clone")}
              onClick={() => copy(`git clone ${url}`)}
            >
              <Copy aria-hidden />
            </Button>
          </div>
          <p className="text-meta text-muted-foreground">{t("git.credentials_help")}</p>
          <p className="text-meta text-muted-foreground">{t("repo.clone_deploy_hint")}</p>
        </div>
      </PopoverPopup>
    </Popover>
  );
}
