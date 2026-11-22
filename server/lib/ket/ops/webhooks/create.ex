defmodule Ket.Ops.Webhooks.Create do
  @moduledoc "Op `webhooks.create` (08 §3.3, 07 §3)."

  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksCreateInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          url: %Schema{
            type: :string,
            maxLength: 2048,
            description: "http(s) URL that receives POSTs"
          },
          events: %Schema{type: :array, minItems: 1, items: %Schema{type: :string}},
          description: %Schema{type: :string, maxLength: 1000},
          secret: %Schema{type: :string, description: "`whsec_<base64>`; generated when absent"}
        }),
      required: [:org_id, :url, :events],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.create",
    summary: "Create a webhook endpoint",
    description: """
    Registers an outbound webhook endpoint of the org: with `env_id` it receives that environment's events, without
    it the org's events (and computed.updated of every environment). `events` lists event types (computed.updated).
    Requests are signed with Standard Webhooks headers (webhook-id, webhook-timestamp, webhook-signature). The
    `whsec_` secret is returned only here, and never to an agent or MCP caller (they may create endpoints; the
    generated secret is then read by a human with the REST API or rotated).
    """,
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:post, "/api/v1/orgs/:org_id/webhooks"},
    risk: :egress,
    secret_output: true,
    toolset: :webhooks,
    undo: {:inverse, "webhooks.delete"},
    # a model never passes a secret (07 §2.1) and never sees the generated one: run/3 leaves it out for them
    sensitive_inputs: [:secret],
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          url: "https://example.com/hooks/ket",
          events: ["computed.updated"]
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
          updated_at: "2026-03-01T10:00:00.000Z",
          secret: "whsec_c2VjcmV0LWV4YW1wbGUtc2VjcmV0LWV4YW1wbGU="
        },
        note: "an environment endpoint"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <- Ket.Webhooks.create_endpoint(opts[:target], Ket.Op.params(input)) do
      out = Endpoint.render(e)
      # an agent/MCP caller reaching it anyway still never sees the secret
      out = if actor.kind in [:agent, :mcp], do: out, else: Map.put(out, :secret, e.secret)

      {:ok, out, %{url: [nil, e.url], events: [nil, e.events]}}
    end
  end
end
