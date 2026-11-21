defmodule Ket.Ops.IncomingWebhooks.Create do
  @moduledoc "Op `incoming_webhooks.create` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksCreateInput",
      type: :object,
      properties:
        Map.merge(Endpoint.env_property(), %{
          name: %Schema{type: :string, pattern: "^[A-Za-z0-9_.-]{1,100}$"},
          scheme: %Schema{
            type: :string,
            enum: ["standard_webhooks", "stripe", "github", "hmac", "none"]
          },
          secret: %Schema{
            type: :string,
            description:
              "standard_webhooks: whsec_<base64>; stripe: required; generated when absent"
          },
          signature_header: %Schema{type: :string, maxLength: 100},
          description: %Schema{type: :string, maxLength: 1000}
        }),
      required: [:env_id, :name, :scheme],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.create",
    summary: "Create an incoming webhook endpoint",
    description: """
    Creates an endpoint third parties POST to (`url`, no Ket key): each request is verified in Ket over the raw
    body by `scheme` (standard_webhooks, stripe, github, hmac, or none), stored, answered 202, and runs the
    environment's `webhooks.incoming(name).receive` script handlers as a durable job. Stripe needs its signing
    secret; the others generate one when absent. The secret is returned only here, and never to an agent or MCP
    caller.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:post, "/api/v1/environments/:env_id/incoming-webhooks"},
    risk: :write,
    toolset: :webhooks,
    undo: {:inverse, "incoming_webhooks.delete"},
    sensitive_inputs: [:secret],
    # the result holds the plaintext secret: never handed to a model (07 §2.1)
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", name: "stripe", scheme: "stripe"},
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
          updated_at: "2026-03-01T10:00:00.000Z",
          secret: "whsec_c2VjcmV0LWV4YW1wbGUtc2VjcmV0"
        },
        note: "Stripe events (pass the endpoint's whsec_ signing secret as secret)"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, e} <- Ket.Webhooks.create_incoming(opts[:target], attrs) do
      out = Endpoint.render(e)
      # an agent/MCP caller reaching it anyway still never sees the secret
      out =
        if actor.kind in [:agent, :mcp] or is_nil(e.secret),
          do: out,
          else: Map.put(out, :secret, e.secret)

      {:ok, out, %{name: [nil, e.name], scheme: [nil, e.scheme]}}
    end
  end
end
