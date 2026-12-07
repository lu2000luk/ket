defmodule Ket.Ops.Offers.Stats do
  @moduledoc "Op `offers.stats` (05 §11.7): grant to redeem conversion per offer and source."

  alias Ket.Growth.Offers
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersStatsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{type: :string, format: :"date-time", description: "default: 30 days ago"},
        to: %Schema{type: :string, format: :"date-time", description: "default: now"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersStatsOutput",
      type: :object,
      properties: %{
        rows: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              offer: %Schema{type: :string},
              source: %Schema{type: :string},
              granted: %Schema{type: :integer},
              redeemed: %Schema{type: :integer},
              redeem_rate: %Schema{type: :number, nullable: true}
            }
          }
        }
      },
      required: [:rows]
    })
  end

  use Ket.Op,
    name: "offers.stats",
    summary: "Offer grant and redemption counts",
    description: """
    Grant to redeem conversion of this environment's offers over [from, to) (default the last 30 days), per
    offer key and grant source (api, script:..., journey:..., member:...), from the $offer_granted and
    $offer_redeemed events (sent for users with an app user id). redeem_rate is redeemed / granted, null without
    grants.
    """,
    permission: "offers:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/offers/stats"},
    risk: :read,
    toolset: :offers,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          rows: [%{offer: "winback", source: "api", granted: 40, redeemed: 10, redeem_rate: 0.25}]
        },
        note: "last 30 days"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {from, to}} <- range(input.from, input.to),
         {:ok, rows} <- Offers.stats(opts[:target].env_id, from, to, Keyword.take(opts, [:conn])),
         do: {:ok, %{rows: rows}}
  end

  @doc false
  # `from`/`to` ISO 8601 inputs (default the last 30 days) as DateTimes
  def range(from, to) do
    now = DateTime.utc_now()

    with {:ok, to} <- time(to, now),
         {:ok, from} <- time(from, DateTime.add(to, -30, :day)) do
      if DateTime.compare(from, to) == :lt,
        do: {:ok, {from, to}},
        else: {:error, Ket.Error.new(:invalid_input, "from must be before to")}
    end
  end

  defp time(nil, default), do: {:ok, default}
  defp time(%DateTime{} = t, _), do: {:ok, t}

  defp time(s, _) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> {:ok, t}
      _ -> {:error, Ket.Error.new(:invalid_input, "from and to are ISO 8601 times")}
    end
  end
end
