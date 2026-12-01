// The agent has no page (owner item 3c): `/agent`, `/agent/$runId` and its `/timeline` and `/audit` tabs are links
// that open the side panel (a run in its wide view, on that tab) over the environment's overview.
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useEffect } from "react";
import { useAgent } from "@/components/agent/panel";
import { RUN_TABS, type RunTab } from "@/components/agent/wide";

export const Route = createFileRoute("/$org/$project/$env/agent/$")({
  component: OpenAgent,
});

function OpenAgent() {
  const { org, project, env } = Route.useRouteContext();
  const { _splat } = Route.useParams();
  const agent = useAgent();
  const navigate = useNavigate();
  // biome-ignore lint/correctness/useExhaustiveDependencies: once per URL
  useEffect(() => {
    const at = `/${org.slug}/${project.slug}/${env.slug}`;
    const [runId, tab] = (_splat ?? "").split("/");
    if (agent && runId)
      agent.openRun(runId, {
        wide: true,
        tab: RUN_TABS.includes(tab as RunTab) ? (tab as RunTab) : "conversation",
        at,
      });
    else agent?.setOpen(true);
    void navigate({ to: at as "/", replace: true });
  }, [_splat]);
  return null;
}
