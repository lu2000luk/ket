defmodule Ket.Ops.IncomingWebhooks.Endpoint do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Webhooks.Incoming
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :env_id,
    :name,
    :scheme,
    :signature_header,
    :timestamp_header,
    :description,
    :enabled,
    :allowed_cidrs,
    :handlers
  ]

  @doc false
  def schemes, do: Enum.map(Incoming.schemes(), &Atom.to_string/1)

  OpenApiSpex.schema(%{
    title: "IncomingWebhook",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`whk_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string, description: "runs `webhooks.receive:<name>`"},
      scheme: %Schema{
        type: :string,
        enum: Incoming.schemes() |> Enum.map(&Atom.to_string/1)
      },
      allowed_cidrs: %Schema{
        type: :array,
        nullable: true,
        items: %Schema{type: :string},
        description: "client addresses allowed to call it (CIDRs); null: any"
      },
      handlers: %Schema{
        type: :array,
        nullable: true,
        items: %Schema{type: :string},
        description: "script slugs whose handlers run; null: every script's"
      },
      signature_header: %Schema{
        type: :string,
        nullable: true,
        description:
          "hmac: header with the hex signature (default x-signature); grafana: default x-grafana-alerting-signature"
      },
      timestamp_header: %Schema{
        type: :string,
        nullable: true,
        description:
          "grafana: the timestamp header; when set the HMAC covers `<timestamp>:<body>` (±5 min)"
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
  def filter_properties,
    do: %{
      allowed_cidrs: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string, maxLength: 43},
        description:
          "IPv4/IPv6 CIDRs or addresses allowed to call the endpoint (e.g. a provider's published ranges)"
      },
      handlers: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string, maxLength: 100},
        description: "script slugs: only their webhooks.receive handlers run for this endpoint"
      }
    }

  @doc false
  def env_property,
    do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}
end
