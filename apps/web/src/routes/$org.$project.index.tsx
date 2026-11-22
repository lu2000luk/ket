import { createFileRoute, redirect } from "@tanstack/react-router";
import { Layers } from "lucide-react";
import { AppShell } from "@/components/shell/app-shell";
import {
  Empty,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { t } from "@/lib/i18n";
import { defaultEnv } from "@/lib/paths";

export const Route = createFileRoute("/$org/$project/")({
  beforeLoad: ({ context }) => {
    const env = defaultEnv(context.org, context.project);
    if (env) throw redirect({ href: `/${context.org.slug}/${context.project.slug}/${env.slug}` });
  },
  component: NoEnvs,
});

function NoEnvs() {
  const { me, org, project } = Route.useRouteContext();
  return (
    <AppShell scope={{ me, org, project }}>
      <Empty>
        <EmptyHeader>
          <EmptyMedia variant="icon">
            <Layers aria-hidden />
          </EmptyMedia>
          <EmptyTitle role="heading" aria-level={1}>
            {t("project.no_envs")}
          </EmptyTitle>
          <EmptyDescription>{t("project.no_envs_body")}</EmptyDescription>
        </EmptyHeader>
      </Empty>
    </AppShell>
  );
}
