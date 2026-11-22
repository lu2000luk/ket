import { createFileRoute, notFound, Outlet } from "@tanstack/react-router";

export const Route = createFileRoute("/$org/$project")({
  beforeLoad: ({ context, params }) => {
    const project = context.org.projects.find((p) => p.slug === params.project);
    if (!project) throw notFound();
    return { project };
  },
  component: Outlet,
});
