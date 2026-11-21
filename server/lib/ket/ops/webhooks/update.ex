defmodule Ket.Ops.Webhooks.Update do
  @moduledoc "Op `webhooks.update` (08 §3.3)."

  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksUpdateInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          id: %Schema{type: :string, description: "`whk_` id"},
          url: %Schema{type: :string, maxLength: 2048},
          events: %Schema{type: :array, minItems: 1, items: %Schema{type: :string}},
          description: %Schema{type: :string, maxLength: 1000},
          enabled: %Schema{
            type: :boolean,
            description: "true re-enables an auto-disabled endpoint"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.update",
    summary: "Update a webhook endpoint",
    description: """
    Changes an endpoint's url, events, description or enabled flag; fields not passed are kept. An endpoint that
    failed for 5 consecutive days is disabled automatically; `enabled: true` turns it back on.
    """,
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:patch, "/api/v1/orgs/:org_id/webhooks/:id"},
    risk: :egress,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          enabled: true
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
        note: "re-enable"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.drop(Ket.Op.params(input), [:id, :env_id, :org_id])

    with {:ok, old} <- Ket.Webhooks.get_endpoint(opts[:target], input.id),
         {:ok, e} <- Ket.Webhooks.update_endpoint(opts[:target], input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(e, k)]} end)
      {:ok, Endpoint.render(e), changes}
    end
  end
end
