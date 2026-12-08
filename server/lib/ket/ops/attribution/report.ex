defmodule Ket.Ops.Attribution.Report do
  @moduledoc "Op `attribution.report` (05 §13.2): conversions and revenue credited to touches per model."

  alias Ket.Ops.Attribution.Run
  alias Ket.Query.Attribution
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionReportInput",
      type: :object,
      properties:
        Run.properties(
          Map.merge(Attribution.attribution_properties(), %{
            models: %Schema{
              type: :array,
              items: %Schema{type: :string, enum: Attribution.models()},
              description: "default all six"
            },
            group_by: %Schema{
              type: :string,
              enum: Attribution.group_bys(),
              description: "default channel"
            }
          })
        ),
      required: [:env_id, :date_range, :goals],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttributionReportOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        timezone: %Schema{type: :string},
        lookback_days: %Schema{type: :integer},
        half_life_days: %Schema{type: :integer},
        group_by: %Schema{type: :string},
        totals: %Schema{type: :object, description: "conversions, revenue"},
        truncated: %Schema{
          type: :object,
          description: "conversions and touchpoints over the caps of 500 per user, left out"
        },
        models: %Schema{
          type: :object,
          description:
            "per model: rows of the group_by fields (channel, campaign, source, medium) with conversions, " <>
              "revenue, share"
        },
        meta: %Schema{type: :object}
      },
      required: [:kind, :models, :totals, :meta]
    })
  end

  use Ket.Op,
    name: "attribution.report",
    summary: "Attribution by model",
    description: """
    Credits each conversion (a goal: an event name or a $pageview path glob) in date_range per model:
    first_touch, last_touch, last_non_direct (one touch), linear (1/n each), time_decay (2^(-days/half_life_days),
    default 7, normalized), position_based (40% first, 40% last, 20% shared by the middle). Touches are the
    converting user's sessions (merged users) that started within lookback_days (default 30) before it, the
    newest 500 per user (and 500 conversions; the rest in truncated); a session's channel is the $channel_type
    rule list, with its UTM campaign, source and medium. A conversion without a (non-direct) touch counts as
    Direct. Conversions are credit sums. Rows per model are grouped by group_by (channel, campaign, source, source_medium,
    channel_campaign) with conversions, revenue (sum of the numeric revenue_property, default revenue) and
    share. filters, exclude_test_accounts and limit as in insights.web; bots are excluded.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/attribution"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          date_range: %{from: "-30d"},
          goals: [%{name: "Purchase", event: "purchase"}]
        },
        output: %{
          kind: "attribution",
          timezone: "UTC",
          lookback_days: 30,
          half_life_days: 7,
          group_by: "channel",
          totals: %{conversions: 12, revenue: 340.0},
          truncated: %{conversions: 0, touchpoints: 0},
          models: %{
            "first_touch" => [%{channel: "Email", conversions: 5, revenue: 120.0, share: 0.4167}],
            "last_non_direct" => [
              %{channel: "Paid Search", conversions: 7, revenue: 220.0, share: 0.5833}
            ],
            "linear" => [
              %{channel: "Paid Search", conversions: 6.5, revenue: 190.0, share: 0.5417}
            ]
          },
          meta: %{query_ms: 40}
        },
        note: "purchases of the last 30 days by channel"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Run.run(:attribution, actor, input, opts, [:models, :group_by])
end
