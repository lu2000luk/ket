defmodule Ket.Ops.Webhooks.Delete do
  @moduledoc "Op `webhooks.delete` (08 §3.3)."

  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksDeleteInput",
      type: :object,
      properties: Map.put(Endpoint.scope_properties(), :id, %Schema{type: :string}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.delete",
    summary: "Delete a webhook endpoint",
    description: "Deletes an endpoint (soft delete). Its pending deliveries are not sent.",
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:delete, "/api/v1/orgs/:org_id/webhooks/:id"},
    risk: :destructive,
    toolset: :webhooks,
    undo: :soft_delete,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          url: "https://example.com/hooks/ket",
          events: ["computed.updated"],
          description: nil,
          enabled: true,
          disabled_reason: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Webhooks.delete_endpoint(opts[:target], input.id),
         do: {:ok, Endpoint.render(e), %{deleted: [false, true]}}
  end
end
