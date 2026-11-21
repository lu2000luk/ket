defmodule Ket.Ops.IncomingWebhooks.Endpoint do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [:id, :env_id, :name, :scheme, :signature_header, :description, :enabled]

  OpenApiSpex.schema(%{
    title: "IncomingWebhook",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`whk_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string, description: "runs `webhooks.receive:<name>`"},
      scheme: %Schema{
        type: :string,
        enum: ["standard_webhooks", "stripe", "github", "hmac", "none"]
      },
      signature_header: %Schema{
        type: :string,
        nullable: true,
        description: "hmac: header with the hex signature (default x-signature)"
      },
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      url: %Schema{type: :string, description: "where the third party POSTs"},
      previous_secret_valid_until: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "after a rotation, the old secret is accepted until then"
      },
      secret: %Schema{type: :string, description: "signing secret; only in the create result"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  # never a secret: a generated one is shown once, by incoming_webhooks.create
  def render(e) do
    e
    |> Map.take(@fields)
    |> Map.merge(%{
      url: Ket.Webhooks.incoming_url(e),
      previous_secret_valid_until: e.previous_expires_at,
      created_at: e.inserted_at,
      updated_at: e.updated_at
    })
  end

  @doc false
  def env_property,
    do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}
end
