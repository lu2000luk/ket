defmodule Ket.Ops.Webhooks.Test do
  @moduledoc "Op `webhooks.test` (08 §3.3): queues a `webhook.test` delivery."

  alias Ket.Ops.Webhooks.{Delivery, Endpoint}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksTestInput",
      type: :object,
      properties: Map.put(Endpoint.scope_properties(), :id, %Schema{type: :string}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.test",
    summary: "Send a test webhook",
    description: """
    Queues a signed `webhook.test` event to the endpoint and returns its delivery (status pending). Read the
    outcome with webhooks.deliveries.
    """,
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Delivery,
    http: {:post, "/api/v1/orgs/:org_id/webhooks/:id/test"},
    risk: :egress,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "wdl_01h455vb4pex5vsknk084sn02q",
          endpoint_id: "whk_01h455vb4pex5vsknk084sn02q",
          type: "webhook.test",
          status: "pending",
          attempts: 0,
          response_status: nil,
          response_body: nil,
          error: nil,
          last_attempt_at: nil,
          created_at: "2026-03-01T10:00:00.000Z"
        },
        note: "ping"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, d} <- Ket.Webhooks.send_test(opts[:target], input.id, actor),
         do: {:ok, Delivery.render(d), %{delivery_id: [nil, d.id]}}
  end
end
