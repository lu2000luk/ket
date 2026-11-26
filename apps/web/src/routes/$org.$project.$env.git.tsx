// /git (08 §13, #173): the project's git repository, browsable like GitHub. State lives in the URL: `ref`, `path`,
// `view` (tree, blob, blame, commits, commit), `sha` and `base` of a commit view, and `#L12-L20` line links.
import { createFileRoute, Link } from "@tanstack/react-router";
import { Settings2 } from "lucide-react";
import { parseGitSearch, RepoBrowser } from "@/components/git/browser";
import { Page, PageHeader, useBase } from "@/components/scripts/parts";
import { NoAccess } from "@/components/states";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/git")({
  validateSearch: parseGitSearch,
  component: GitPage,
});

function GitPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  const base = useBase();
  if (!can(project, "scripts:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("repo.title")}
        description={t("repo.description")}
        actions={
          <Button variant="ghost" render={<Link to={`${base}/settings/git` as "/"} />}>
            <Settings2 aria-hidden />
            {t("repo.settings")}
          </Button>
        }
      />
      <RepoBrowser search={search} />
    </Page>
  );
}
