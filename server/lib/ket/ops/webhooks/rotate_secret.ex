defmodule Ket.Ops.Webhooks.RotateSecret do
  @moduledoc "Op `webhooks.rotate_secret` (08 §3.3): a new signing secret, the old one still signing for 24 h."

  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksRotateSecretInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          id: %Schema{type: :string, description: "`whk_` id"},
          secret: %Schema{type: :string, description: "`whsec_<base64>`; generated when absent"}
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.rotate_secret",
    summary: "Rotate a webhook endpoint's secret",
    description: """
    Replaces the endpoint's `whsec_` signing secret (generated unless `secret` is given) and returns it once. For
    24 h every request carries two signatures in webhook-signature (space-separated): one with the new secret and
    one with the old, so a receiver can switch to the new secret without rejecting a delivery. Only one old
    secret is kept: rotating again within 24 h retires the oldest at once. A concurrent rotation gets a conflict.
    An agent or MCP caller never passes or sees the secret.
    """,
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Endpoint,
    http: {:post, "/api/v1/orgs/:org_id/webhooks/:id/rotate-secret"},
    risk: :write,
    secret_output: true,
    toolset: :webhooks,
    sensitive_inputs: [:secret],
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: nil,
          url: "https://example.com/hooks/ket",
          events: ["member.added"],
          description: nil,
          enabled: true,
          disabled_reason: nil,
          previous_secret_valid_until: "2026-03-02T10:00:00.000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z",
          secret: "whsec_c2VjcmV0LWV4YW1wbGUtc2VjcmV0LWV4YW1wbGU="
        },
        note: "an org-level endpoint"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <-
           Ket.Webhooks.rotate_secret(opts[:target], input.id, Ket.Op.params(input)[:secret]) do
      out = Endpoint.render(e)
      # an agent/MCP caller reaching it anyway still never sees the secret
      out = if actor.kind in [:agent, :mcp], do: out, else: Map.put(out, :secret, e.secret)
      # the secret itself never reaches the audit row
      {:ok, out, %{secret_rotated: [false, true]}}
    end
  end
end
