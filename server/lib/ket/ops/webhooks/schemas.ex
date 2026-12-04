defmodule Ket.Ops.Webhooks.Endpoint do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [:id, :org_id, :env_id, :url, :events, :description, :enabled, :disabled_reason]

  OpenApiSpex.schema(%{
    title: "WebhookEndpoint",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`whk_` id"},
      org_id: %Schema{type: :string},
      env_id: %Schema{
        type: :string,
        nullable: true,
        description: "null for an org-level endpoint"
      },
      url: %Schema{type: :string},
      events: %Schema{type: :array, items: %Schema{type: :string}},
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      disabled_reason: %Schema{type: :string, nullable: true},
      secret: %Schema{
        type: :string,
        description: "`whsec_` signing secret; only in the create and rotate_secret results"
      },
      previous_secret_valid_until: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "after webhooks.rotate_secret: until then requests are also signed with the old secret"
      },
      health: %Schema{
        type: :object,
        description:
          "webhooks.get only: {last_24h: {succeeded, failed, pending}, success_rate, last_success_at, last_failure_at, failing_since}"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  # never the secret: it is shown once, by webhooks.create
  def render(e),
    do:
      e
      |> Map.take(@fields)
      |> Map.merge(%{
        created_at: e.inserted_at,
        updated_at: e.updated_at,
        previous_secret_valid_until: valid_until(e.previous_expires_at)
      })

  defp valid_until(nil), do: nil

  defp valid_until(at),
    do: if(DateTime.compare(at, DateTime.utc_now()) == :gt, do: at)

  @doc false
  def scope_properties,
    do: %{
      env_id: %Schema{
        type: :string,
        description:
          "Environment id (`env_...`) of an environment endpoint; absent for an org-level one"
      },
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"}
    }
end

defmodule Ket.Ops.Webhooks.Delivery do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :endpoint_id,
    :type,
    :status,
    :attempts,
    :response_status,
    :response_body,
    :error,
    :last_attempt_at,
    :request_id
  ]

  OpenApiSpex.schema(%{
    title: "WebhookDelivery",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`wdl_` id, sent as `webhook-id`"},
      endpoint_id: %Schema{type: :string},
      type: %Schema{type: :string},
      status: %Schema{type: :string, enum: ["pending", "succeeded", "failed"]},
      attempts: %Schema{type: :integer},
      response_status: %Schema{type: :integer, nullable: true},
      response_body: %Schema{type: :string, nullable: true, description: "first 1 KiB"},
      error: %Schema{type: :string, nullable: true},
      last_attempt_at: %Schema{type: :string, format: :"date-time", nullable: true},
      request_id: %Schema{
        type: :string,
        nullable: true,
        description: "`req_...` of the request that caused the event (its kept request trace)"
      },
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(d), do: d |> Map.take(@fields) |> Map.put(:created_at, d.inserted_at)
end
