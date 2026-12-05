// `/admin/requests/$requestId` (13 §19): one kept env-less request.
import { createFileRoute } from "@tanstack/react-router";
import { RequestDetailPage } from "@/components/requests/detail";

export const Route = createFileRoute("/admin/requests/$requestId")({ component: AdminRequest });

function AdminRequest() {
  const { org } = Route.useRouteContext();
  const { requestId } = Route.useParams();
  return (
    <RequestDetailPage
      key={requestId}
      op="request_traces.get_instance"
      input={{ org_id: org.id }}
      id={requestId}
      base={null}
      listHref="/admin/requests"
      userHref={null}
    />
  );
}
