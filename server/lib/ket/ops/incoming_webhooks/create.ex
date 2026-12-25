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
        Endpoint.env_property()
        |> Map.merge(Endpoint.filter_properties())
        |> Map.merge(%{
          name: %Schema{type: :string, pattern: "^[A-Za-z0-9_.-]{1,100}$"},
          scheme: %Schema{type: :string, enum: Endpoint.schemes()},
          secret: %Schema{
            type: :string,
            description:
              "standard_webhooks: whsec_<base64>; stripe, slack, shopify, twilio: required; basic: user:password; generated when absent"
          },
          signature_header: %Schema{type: :string, maxLength: 100},
          timestamp_header: %Schema{type: :string, maxLength: 100},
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
    body by `scheme` (standard_webhooks, stripe, github, gitlab, gitea, slack, shopify, twilio, jwt, basic, hmac,
    bearer, grafana, cap, typeform, tally, surveymonkey, url_secret (`?key=` in the URL),
    docusign, dropbox_sign, documenso, opensign or none), stored, answered 202, and runs the environment's `webhooks.incoming(name).receive` script handlers
    as a durable job. Stripe, Slack, Shopify and Twilio need the provider's signing secret; the others generate one
    when absent. `allowed_cidrs` limits the callers' addresses, `handlers` the scripts that run. The secret is
    returned only here, and never to an agent or MCP caller (they may create endpoints that generate one).
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:post, "/api/v1/environments/:env_id/incoming-webhooks"},
    risk: :write,
    secret_output: true,
    toolset: :webhooks,
    undo: {:inverse, "incoming_webhooks.delete"},
    # a model never passes a secret (07 §2.1) and never sees a generated one: run/3 leaves it out for them
    sensitive_inputs: [:secret],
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
        if Ket.Actor.model?(actor) or is_nil(e.secret),
          do: out,
          else: Map.put(out, :secret, e.secret)

      {:ok, out, %{name: [nil, e.name], scheme: [nil, e.scheme]}}
    end
  end
end
