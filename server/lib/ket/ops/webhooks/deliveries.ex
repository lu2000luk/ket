defmodule Ket.Ops.Webhooks.Deliveries do
  @moduledoc "Op `webhooks.deliveries` (08 §3.3): the delivery log of an endpoint."

  alias Ket.Ops.Page
  alias Ket.Ops.Webhooks.{Delivery, Endpoint}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksDeliveriesInput",
      type: :object,
      properties:
        Endpoint.scope_properties()
        |> Map.merge(Page.input())
        |> Map.put(:id, %Schema{type: :string, description: "`whk_` endpoint id"}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksDeliveriesOutput",
      type: :object,
      properties: %{
        deliveries: %Schema{type: :array, items: Delivery},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "webhooks.deliveries",
    summary: "List webhook deliveries",
    description: """
    The deliveries of an endpoint, newest first, `limit` per page (default 50; pass `next` as `after`): event
    type, status (pending, succeeded, failed), attempts, last response status and the first 1 KiB of its body, or
    the error.
    """,
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Output,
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
        output: %{
          deliveries: [
            %{
              id: "wdl_01h455vb4pex5vsknk084sn02q",
              endpoint_id: "whk_01h455vb4pex5vsknk084sn02q",
              type: "computed.updated",
              status: "succeeded",
              attempts: 1,
              response_status: 200,
              response_body: "ok",
              error: nil,
              last_attempt_at: "2026-03-01T10:00:01.000Z",
              created_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "recent deliveries"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ds, next}} <-
           Ket.Webhooks.list_deliveries(opts[:target], input.id, Page.opts(input)),
         do: {:ok, %{deliveries: Enum.map(ds, &Delivery.render/1), next: next}}
  end
end
