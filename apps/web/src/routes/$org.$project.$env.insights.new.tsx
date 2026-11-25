// `/insights/new?kind=…&q=…` (08 §2.5): the builder for a new insight; its state lives in `?q=` so a half-built
// insight survives reloads and can be shared as a link. `?kind=sql` is the SQL editor's job: it redirects to `/sql`.
import { createFileRoute, redirect } from "@tanstack/react-router";
import { useCallback } from "react";
import { InsightEditor } from "@/components/insights/editor";
import { NoAccess } from "@/components/states";
import { decodeQuery, normalize } from "@/lib/insights/ast";
import type { InsightQuery } from "@/lib/insights/types";
import { can } from "@/lib/session";

interface Search {
  kind?: string;
  q?: unknown;
}

export const Route = createFileRoute("/$org/$project/$env/insights/new")({
  validateSearch: (s: Record<string, unknown>): Search => ({
    ...(typeof s.kind === "string" ? { kind: s.kind } : {}),
    ...(s.q && (typeof s.q === "string" || typeof s.q === "object") ? { q: s.q } : {}),
  }),
  beforeLoad: ({ search, params }) => {
    if (search.kind === "sql")
      throw redirect({ to: "/$org/$project/$env/sql", params, replace: true });
  },
  component: NewInsight,
});

function NewInsight() {
  const { org, project, env } = Route.useRouteContext();
  const search = Route.useSearch();
  const navigate = Route.useNavigate();
  // the editor owns the state after mount; the URL only mirrors it
  const initial = decodeQuery(search.q, search.kind);
  const mirror = useCallback(
    (q: InsightQuery) =>
      void navigate({ search: { kind: q.kind, q: normalize(q) }, replace: true }),
    [navigate],
  );
  if (!can(project, "insights:read")) return <NoAccess />;
  return (
    <InsightEditor
      key={env.id}
      org={org}
      project={project}
      env={env}
      initial={initial}
      onQueryChange={mirror}
    />
  );
}
