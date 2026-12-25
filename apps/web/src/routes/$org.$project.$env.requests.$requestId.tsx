// `/requests/$requestId` (13 §19): one kept request by `req_`, `air_`, trace id or client request id.
import { createFileRoute } from "@tanstack/react-router";
import { EdgeConnect } from "@/components/cloudflare/banner";
import { RequestDetailPage } from "@/components/requests/detail";
import { NoAccess } from "@/components/states";
import { can } from "@/lib/session";

export const Route = createFileRoute("/$org/$project/$env/requests/$requestId")({
  component: Request,
});

function Request() {
  const { org, project, env } = Route.useRouteContext();
  const { requestId } = Route.useParams();
  const base = `/${org.slug}/${project.slug}/${env.slug}`;
  if (!can(project, "analytics:read")) return <NoAccess />;
  return (
    <RequestDetailPage
      key={requestId}
      op="request_traces.get"
      input={{ env_id: env.id }}
      id={requestId}
      base={base}
      listHref={`${base}/requests`}
      connect={<EdgeConnect org={org} envId={env.id} />}
      userHref={(id) => `${base}/users/${id}`}
      exportScope={{
        org_id: org.id,
        project_id: project.id,
        env_id: env.id,
        canSend: can(project, "integrations:read"),
      }}
    />
  );
}
