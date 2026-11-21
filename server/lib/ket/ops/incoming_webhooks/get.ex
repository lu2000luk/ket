defmodule Ket.Ops.IncomingWebhooks.Get do
  @moduledoc "Op `incoming_webhooks.get` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksGetInput",
      type: :object,
      properties: Map.put(Endpoint.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.get",
    summary: "Get an incoming webhook endpoint",
    description:
      "Reads one incoming endpoint (name, scheme, url, enabled). Secrets are never returned.",
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:get, "/api/v1/environments/:env_id/incoming-webhooks/:id"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "stripe",
          scheme: "stripe",
          signature_header: nil,
          description: nil,
          enabled: true,
          url: "https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q",
          previous_secret_valid_until: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "one endpoint"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Webhooks.get_incoming(opts[:target], input.id),
         do: {:ok, Endpoint.render(e)}
  end
end
