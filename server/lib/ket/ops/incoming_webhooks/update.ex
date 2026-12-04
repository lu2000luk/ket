defmodule Ket.Ops.IncomingWebhooks.Update do
  @moduledoc "Op `incoming_webhooks.update` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksUpdateInput",
      type: :object,
      properties:
        Endpoint.env_property()
        |> Map.merge(Endpoint.filter_properties())
        |> Map.merge(%{
          id: %Schema{type: :string, description: "`whk_` id"},
          name: %Schema{type: :string, pattern: "^[A-Za-z0-9_.-]{1,100}$"},
          description: %Schema{type: :string, maxLength: 1000},
          enabled: %Schema{type: :boolean},
          signature_header: %Schema{type: :string, maxLength: 100},
          timestamp_header: %Schema{type: :string, maxLength: 100},
          secret: %Schema{
            type: :string,
            description: "a new secret; the old one stays valid for 24 h"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.update",
    summary: "Update an incoming webhook endpoint",
    description: """
    Changes an incoming endpoint's name, description, enabled flag, signature_header or timestamp_header; fields
    not passed are kept. A new `secret` rotates it: requests signed with the previous secret are accepted for 24 h
    more. The scheme cannot change. A disabled endpoint answers 401 like an unknown one.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:patch, "/api/v1/environments/:env_id/incoming-webhooks/:id"},
    risk: :write,
    toolset: :webhooks,
    sensitive_inputs: [:secret],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "stripe",
          scheme: "stripe",
          signature_header: nil,
          description: nil,
          enabled: false,
          url: "https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q",
          previous_secret_valid_until: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.drop(Ket.Op.params(input), [:id, :env_id])

    with {:ok, old} <- Ket.Webhooks.get_incoming(opts[:target], input.id),
         {:ok, e} <- Ket.Webhooks.update_incoming(opts[:target], input.id, attrs) do
      changes =
        attrs
        |> Map.delete(:secret)
        |> Map.new(fn {k, _} -> {k, [Map.get(old, k), Map.get(e, k)]} end)

      # the secret itself never reaches the audit row
      changes =
        if Map.has_key?(attrs, :secret),
          do: Map.put(changes, :secret_rotated, [false, true]),
          else: changes

      {:ok, Endpoint.render(e), changes}
    end
  end
end
