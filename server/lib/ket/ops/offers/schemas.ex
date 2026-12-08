defmodule Ket.Ops.Offers.Item do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Growth.Offers
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Offer",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`ofr_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: Offers.kinds()},
      constraints: %Schema{type: :object},
      client_visible: %Schema{type: :boolean},
      archived: %Schema{type: :boolean},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def constraints,
    do: %Schema{
      type: :object,
      description:
        "min / max (number kinds), default_ttl_ms (<= 3650 days), max_active_per_user (1..1000: active offers " <>
          "of any key incl. this one), eligible (KEX boolean over the flag context: user.kv, user.counts, ...)",
      properties: %{
        min: %Schema{type: :number},
        max: %Schema{type: :number},
        default_ttl_ms: %Schema{type: :integer, minimum: 1},
        max_active_per_user: %Schema{type: :integer, minimum: 1, maximum: 1000},
        eligible: %Schema{type: :string, maxLength: 4000}
      },
      additionalProperties: false
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "ofr_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          name: "Win-back discount",
          description: nil,
          kind: "percent_off",
          constraints: %{"max" => 30, "default_ttl_ms" => 604_800_000},
          client_visible: true,
          archived: false,
          inserted_at: "2026-11-21T10:00:00.000000Z",
          updated_at: "2026-11-21T10:00:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Offers.Grant do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Flags.OverrideView
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OfferGrant",
    type: :object,
    properties: %{
      key: %Schema{type: :string},
      offer_id: %Schema{type: :string, nullable: true},
      value: %Schema{description: "a number, or an object for custom offers"},
      granted_at: %Schema{type: :integer, description: "epoch ms"},
      expires_at: %Schema{
        type: :integer,
        nullable: true,
        description: "epoch ms; null: no expiry"
      },
      source: %Schema{
        type: :string,
        description: "api, script:scv_..., journey:jrn_..., member:..."
      },
      redeemed_at: %Schema{type: :integer, nullable: true},
      order_id: %Schema{type: :string, nullable: true}
    }
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          key: "winback",
          offer_id: "ofr_01h455vb4pex5vsknk084sn02q",
          value: 20,
          granted_at: 1_772_359_200_000,
          expires_at: 1_772_964_000_000,
          source: "api",
          redeemed_at: nil,
          order_id: nil
        },
        over
      )

  @doc false
  def user_properties, do: OverrideView.user_properties()

  @doc false
  def user(input), do: OverrideView.user(input)

  @doc false
  # an API or member write is synced to disk after commit (as flags.set_user_override); a script's is flushed on
  # the owner's interval
  def sync_after_commit(%Ket.Actor{kind: :script}, _env_id, _usr), do: :ok

  def sync_after_commit(_actor, env_id, usr),
    do: Ket.Repo.after_commit(fn -> Ket.UserKV.sync(env_id, usr) end)

  @doc false
  # the grant's `source`: a script's version, a member, or the API
  def source(%Ket.Actor{kind: :script} = a), do: "script:" <> to_string(a.id)
  def source(%Ket.Actor{kind: :member} = a), do: "member:" <> to_string(a.id)
  def source(_actor), do: "api"
end
