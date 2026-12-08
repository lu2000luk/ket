defmodule Ket.Ops.Offers.Redeem do
  @moduledoc "Op `offers.redeem` (05 §11.7): marks a user's grant redeemed (CAS); the write runs in `prepare/3`."

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Grant
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersRedeemInput",
      type: :object,
      properties:
        Map.merge(Grant.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, description: "the offer key"},
          order_id: %Schema{
            type: :string,
            maxLength: 200,
            description: "the app's order, kept on the grant"
          }
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersRedeemOutput",
      type: :object,
      properties: %{user_id: %Schema{type: :string}, key: %Schema{type: :string}, grant: Grant},
      required: [:user_id, :key, :grant]
    })
  end

  use Ket.Op,
    name: "offers.redeem",
    summary: "Redeem a user's offer",
    description: """
    Redeems one user's active grant of offer `key` (app_user_id, or user_id usr_...), optionally recording the
    app's order_id. A compare-and-set on the stored grant: a second or concurrent redemption fails with conflict
    (details.reason already_redeemed), as do expired (expired) and missing (not_granted) grants. A redeemed
    grant is no longer active. Emits $offer_redeemed (with the grant's source, for offers.stats). Server keys
    only: public keys cannot redeem.
    """,
    permission: "offers:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/offers/:key/redeem"},
    risk: :write,
    toolset: :offers,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          app_user_id: "u_42",
          order_id: "ord_981"
        },
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          grant: Grant.example(%{redeemed_at: 1_772_400_000_000, order_id: "ord_981"})
        },
        note: "checkout applied the discount"
      }
    ]

  @impl true
  def prepare(_actor, input, opts),
    do: with({:ok, w} <- write(input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(actor, input, opts) do
    with {:ok, out} <- written(input, opts) do
      Grant.sync_after_commit(actor, opts[:target].env_id, out.user_id)

      {:ok, out,
       %{key: input.key, user_id: [nil, out.user_id], redeemed_at: [nil, out.grant.redeemed_at]}}
    end
  end

  defp written(input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> write(input, opts)
    end
  end

  defp write(input, opts),
    do:
      Offers.redeem(opts[:target].env_id, Grant.user(input), input.key,
        order_id: input.order_id,
        timeout: opts[:timeout]
      )
end
