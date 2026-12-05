defmodule Ket.Ops.Referrals.Program do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ReferralProgram",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`rfp_` id"},
      env_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      destination_url: %Schema{type: :string},
      conversion_event: %Schema{type: :string},
      rules: %Schema{type: :object},
      status: %Schema{type: :string, enum: ~w(active paused)},
      checked_until: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def rules,
    do: %Schema{
      type: :object,
      description:
        "window_days (1..365, default 30), max_rewards_per_referrer (converted referrals per referrer, " <>
          "default no cap), block_same_device (default true)",
      properties: %{
        window_days: %Schema{type: :integer, minimum: 1, maximum: 365},
        max_rewards_per_referrer: %Schema{type: :integer, minimum: 1, nullable: true},
        block_same_device: %Schema{type: :boolean}
      },
      additionalProperties: false
    }

  @doc false
  def properties,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      destination_url: %Schema{
        type: :string,
        maxLength: 4096,
        description: "http(s) page the share link redirects to, with ket_ref=<code> added"
      },
      conversion_event: %Schema{type: :string, minLength: 1, maxLength: 200},
      rules: rules(),
      status: %Schema{type: :string, enum: ~w(active paused)}
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "rfp_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "friends",
          name: "Invite a friend",
          destination_url: "https://example.com/signup",
          conversion_event: "subscription_started",
          rules: %{
            "window_days" => 30,
            "block_same_device" => true,
            "max_rewards_per_referrer" => 10
          },
          status: "active",
          checked_until: nil,
          inserted_at: "2026-11-21T10:00:00.000000Z",
          updated_at: "2026-11-21T10:00:00.000000Z"
        },
        over
      )
end
