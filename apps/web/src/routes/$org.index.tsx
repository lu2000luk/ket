import { createFileRoute, Link } from "@tanstack/react-router";
import { FolderGit2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Card, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { roleLabel, t } from "@/lib/i18n";
import { defaultEnv } from "@/lib/paths";

export const Route = createFileRoute("/$org/")({ component: OrgHome });

function OrgHome() {
  const { org } = Route.useRouteContext();
  return (
    <div className="flex flex-col gap-6 p-6">
      <header className="min-w-0">
        <h1 className="break-words font-semibold text-2xl">{org.name}</h1>
        <p className="text-muted-foreground text-sm">
          {t("org.subtitle", { role: roleLabel(org.role) })}
        </p>
      </header>
      {org.projects.length === 0 ? (
        <Empty>
          <EmptyHeader>
            <EmptyMedia variant="icon">
              <FolderGit2 aria-hidden />
            </EmptyMedia>
            <EmptyTitle>{t("org.no_projects")}</EmptyTitle>
            <EmptyDescription>{t("org.no_projects_body")}</EmptyDescription>
          </EmptyHeader>
        </Empty>
      ) : (
        <ul
          className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3"
          aria-label={t("switcher.projects")}
        >
          {org.projects.map((p) => {
            const e = defaultEnv(org, p);
            return (
              <li key={p.id}>
                <Card className="relative h-full">
                  <CardHeader>
                    <CardTitle className="min-w-0 break-words">
                      <Link
                        to={
                          (e ? `/${org.slug}/${p.slug}/${e.slug}` : `/${org.slug}/${p.slug}`) as "/"
                        }
                        className="rounded-sm outline-none after:absolute after:inset-0 after:rounded-xl focus-visible:after:ring-2 focus-visible:after:ring-ring"
                      >
                        {p.name}
                      </Link>
                    </CardTitle>
                    <CardDescription>
                      {t("org.envs", { n: p.environments.length })}
                      {p.role && (
                        <Badge variant="outline" className="ms-2">
                          {roleLabel(p.role)}
                        </Badge>
                      )}
                    </CardDescription>
                  </CardHeader>
                </Card>
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}
