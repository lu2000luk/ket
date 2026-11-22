// `/settings/git` (08 §2.5, P; 03 §21): clone URL, env branches with their deploy state, and the repo settings
// (git_repos.get / git_settings.update). Branch, remote and deploy-request screens are the script track's (#101).
import type { Schemas } from "@ket/api";
import { createFileRoute } from "@tanstack/react-router";
import { Loaded, OpSettings, Section, SettingsPage } from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/settings/git")({
  component: GitSettings,
});

function GitSettings() {
  const { project } = Route.useRouteContext();
  const q = useOpQuery<Schemas["GitRepo"]>("git_repos.get", { project_id: project.id });
  return (
    <SettingsPage title={t("nav.git")} description={t("settings.git_body")}>
      <Loaded q={q}>
        {(r) => (
          <>
            <Section title={t("settings.clone")}>
              <code className="break-all font-mono text-sm">
                {`${globalThis.location?.origin ?? ""}${r.clone_path ?? ""}`}
              </code>
              <p className="mt-2 text-muted-foreground text-xs">{t("settings.clone_help")}</p>
            </Section>
            <Section title={t("settings.env_branches")}>
              <Table aria-label={t("settings.env_branches")}>
                <TableHeader>
                  <TableRow>
                    <TableHead>{t("settings.branch")}</TableHead>
                    <TableHead>{t("settings.head")}</TableHead>
                    <TableHead>{t("settings.deployed")}</TableHead>
                    <TableHead>{t("settings.ahead")}</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {(r.envs ?? []).map((e) => (
                    <TableRow key={e.env_id}>
                      <TableCell className="font-mono">
                        {e.branch}
                        {e.protected && (
                          <Badge variant="outline" className="ms-2">
                            {t("settings.protected")}
                          </Badge>
                        )}
                      </TableCell>
                      <TableCell className="font-mono">{e.head?.slice(0, 10) ?? "—"}</TableCell>
                      <TableCell className="font-mono">{e.deployed?.slice(0, 10) ?? "—"}</TableCell>
                      <TableCell className="tabular-nums">{e.ahead ?? 0}</TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            </Section>
            <Section title={t("settings.repo_settings")}>
              <OpSettings
                value={r}
                update="git_settings.update"
                input={{ project_id: project.id }}
                canWrite={can(project, "scripts:admin")}
                fields={[
                  { name: "default_branch", label: t("settings.default_branch"), kind: "text" },
                  {
                    name: "protected",
                    label: t("settings.protected_patterns"),
                    kind: "lines",
                    help: t("settings.protected_help"),
                  },
                  {
                    name: "max_branches",
                    label: t("settings.max_branches"),
                    kind: "number",
                    min: 1,
                  },
                ]}
              />
            </Section>
          </>
        )}
      </Loaded>
    </SettingsPage>
  );
}
