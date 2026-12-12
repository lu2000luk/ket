defmodule Ket.Ops.Referrals.Stats do
  @moduledoc "Op `referrals.stats` (05 §14.1): a program's codes, clicks and conversions."

  alias Ket.Growth.Referrals
  alias Ket.Ops.Offers.Stats, as: OfferStats
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsStatsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`rfp_` id or key"},
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "clicks from (default: 30 days ago)"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "clicks until (default: now)"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsStatsOutput",
      type: :object,
      properties: %{
        program: %Schema{type: :string},
        program_id: %Schema{type: :string},
        codes: %Schema{type: :integer, description: "codes issued"},
        clicks: %Schema{
          type: :integer,
          nullable: true,
          description: "$referral_click in the range"
        },
        filtered_clicks: %Schema{
          type: :integer,
          nullable: true,
          description: "visits the click filters dropped in the range ($referral_click_filtered)"
        },
        conversions: %Schema{type: :integer, description: "converted referrals (all time)"},
        blocked: %Schema{
          type: :object,
          description: "referrals not rewarded, per reason: self_referral, same_device, capped"
        },
        conversion_rate: %Schema{
          type: :number,
          nullable: true,
          description: "conversions / codes"
        },
        top_referrers: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{user_id: %Schema{type: :string}, conversions: %Schema{type: :integer}}
          }
        }
      },
      required: [:program, :codes, :conversions, :blocked, :top_referrers]
    })
  end

  use Ket.Op,
    name: "referrals.stats",
    summary: "Referral program results",
    description: """
    A referral program's codes issued, converted referrals, referrals blocked by the fraud checks per reason
    (self_referral, same_device, capped), conversions per code, the top 20 referrers by conversions, and the
    share-link clicks ($referral_click) and the visits the click filters dropped (filtered_clicks) over [from, to)
    (default the last 30 days; null when the analytics store is unreachable).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/referral-programs/:id/stats"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "friends"},
        output: %{
          program: "friends",
          program_id: "rfp_01h455vb4pex5vsknk084sn02q",
          codes: 120,
          clicks: 340,
          filtered_clicks: 25,
          conversions: 18,
          blocked: %{"self_referral" => 2},
          conversion_rate: 0.15,
          top_referrers: [%{user_id: "usr_01h455vb4pex5vsknk084sn02q", conversions: 4}]
        },
        note: "last 30 days of clicks"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {from, to}} <- OfferStats.range(input.from, input.to),
         do:
           Referrals.stats(opts[:target].env_id, input.id, from, to, Keyword.take(opts, [:conn]))
  end
end
