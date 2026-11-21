defmodule Ket.Ops.Webhooks.Deliveries do
  @moduledoc "Op `webhooks.deliveries` (08 §3.3): the delivery log of an endpoint."

  alias Ket.Ops.Webhooks.{Delivery, Endpoint}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksDeliveriesInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          id: %Schema{type: :string, description: "`whk_` endpoint id"},
          limit: %Schema{type: :integer, minimum: 1, maximum: 100}
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.deliveries",
    summary: "List webhook deliveries",
    description: """
    The newest deliveries of an endpoint (default 50, at most 100): event type, status (pending, succeeded,
    failed), attempts, last response status and the first 1 KiB of its body, or the error.
    """,
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Delivery,
    http: {:get, "/api/v1/orgs/:org_id/webhooks/:id/deliveries"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q"
        },
        note: "recent deliveries"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, ds} <- Ket.Webhooks.list_deliveries(opts[:target], input.id, input.limit || 50),
         do: {:ok, %{deliveries: Enum.map(ds, &Delivery.render/1)}}
  end
end
