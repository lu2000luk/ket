defmodule Ket.Ops.Webhooks.Get do
  @moduledoc "Op `webhooks.get` (08 §3.3)."

  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksGetInput",
      type: :object,
      properties: Map.put(Endpoint.scope_properties(), :id, %Schema{type: :string}),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.get",
    summary: "Get a webhook endpoint",
    description:
      "Reads one endpoint (url, events, enabled, disabled_reason) and its delivery health: the last 24 h " <>
        "counts per status, success rate, last success and failure, and failing_since (endpoints failing 5 " <>
        "days are disabled). The secret is never returned.",
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:get, "/api/v1/orgs/:org_id/webhooks/:id"},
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
        note: "one endpoint"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Webhooks.get_endpoint(opts[:target], input.id),
         do: {:ok, Map.put(Endpoint.render(e), :health, Ket.Webhooks.health(e))}
  end
end
