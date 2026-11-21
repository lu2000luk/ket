defmodule Ket.Ops.Webhooks.List do
  @moduledoc "Op `webhooks.list` (08 §3.3)."

  alias Ket.Ops.Webhooks.Endpoint

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksListInput",
      type: :object,
      properties: Endpoint.scope_properties(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.list",
    summary: "List webhook endpoints",
    description: """
    Lists the webhook endpoints of an environment (`env_id`) or the org-level ones (`org_id`), oldest first.
    Secrets are never returned.
    """,
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:get, "/api/v1/orgs/:org_id/webhooks"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        note: "an environment's endpoints"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do:
      {:ok,
       %{endpoints: Enum.map(Ket.Webhooks.list_endpoints(opts[:target]), &Endpoint.render/1)}}
end
