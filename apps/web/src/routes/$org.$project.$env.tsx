import { createFileRoute, notFound, Outlet, useNavigate } from "@tanstack/react-router";
import { useEffect } from "react";
import { AnnotationsProvider } from "@/components/annotations/context";
import { AppShell } from "@/components/shell/app-shell";
import { rememberEnv } from "@/lib/paths";
import { onTabMessage } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env")({
  beforeLoad: ({ context, params }) => {
    const env = context.project.environments.find((e) => e.slug === params.env);
    if (!env) throw notFound();
    return { env };
  },
  head: ({ match }) => ({
    meta: [
      { title: `${match.context.project?.name ?? ""} · ${match.context.env?.name ?? ""} · Ket` },
    ],
  }),
  component: EnvLayout,
});

function EnvLayout() {
  const { me, org, project, env } = Route.useRouteContext();
  const navigate = useNavigate();

  useEffect(
    () => rememberEnv(org.slug, project.slug, env.slug),
    [org.slug, project.slug, env.slug],
  );

  // 08 §2.8 multi-tab: an env switch in another tab of the same project follows here
  useEffect(
    () =>
      onTabMessage((msg) => {
        const prefix = `/${org.slug}/${project.slug}/`;
        if (msg.type !== "env" || !msg.path.startsWith(prefix)) return;
        if (msg.path.slice(prefix.length).split("/")[0] !== env.slug)
          void navigate({ href: msg.path });
      }),
    [org.slug, project.slug, env.slug, navigate],
  );

  return (
    <AppShell scope={{ me, org, project, env }}>
      <AnnotationsProvider org={org} project={project} env={env}>
        <Outlet />
      </AnnotationsProvider>
    </AppShell>
  );
}
