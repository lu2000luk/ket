// /git (08 §13, #173): the project's git repository, browsable like GitHub. State lives in the URL: `ref`, `path`,
// `view` (tree, blob, blame, commits, commit), `sha` and `base` of a commit view, and `#L12-L20` line links.
import { createFileRoute } from "@tanstack/react-router";
import { Settings2 } from "lucide-react";
import { parseGitSearch, RepoBrowser } from "@/components/git/browser";
import { EnvLink, Page, PageHeader } from "@/components/scripts/parts";
import { NoAccess } from "@/components/states";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/git")({
  validateSearch: parseGitSearch,
  component: GitPage,
});

function GitPage() {
  const { project } = Route.useRouteContext();
  const search = Route.useSearch();
  if (!can(project, "scripts:read")) return <NoAccess />;
  return (
    <Page>
      <PageHeader
        title={t("repo.title")}
        description={t("repo.description")}
        actions={
          <EnvLink
            to="/settings/git"
            className="flex items-center gap-1.5 font-medium text-sm underline-offset-4 hover:underline [&_svg]:size-4"
          >
            <Settings2 aria-hidden />
            {t("repo.settings")}
          </EnvLink>
        }
      />
      <RepoBrowser search={search} />
    </Page>
  );
}
