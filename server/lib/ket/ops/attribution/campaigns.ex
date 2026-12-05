defmodule Ket.Ops.Attribution.Campaigns do
  @moduledoc "Op `campaigns.report` (05 §13.3): UTM campaign by channel with attributed conversions."

  alias Ket.Ops.Attribution.Run
  alias Ket.Query.Attribution
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CampaignsReportInput",
      type: :object,
      properties:
        Run.properties(
          Map.put(
            Attribution.attribution_properties(),
            :model,
            %Schema{
              type: :string,
              enum: Attribution.models(),
              description: "default last_non_direct"
            }
          )
        ),
      required: [:env_id, :date_range, :goals],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CampaignsReportOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        model: %Schema{type: :string},
        timezone: %Schema{type: :string},
        lookback_days: %Schema{type: :integer},
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "campaign (null: no UTM campaign), channel, visitors, sessions, bounce_rate, converting_sessions, " <>
              "conversion_rate, conversions and revenue attributed by model"
        },
        meta: %Schema{type: :object}
      },
      required: [:kind, :rows, :meta]
    })
  end

  use Ket.Op,
    name: "campaigns.report",
    summary: "Campaigns report",
    description: """
    One row per (UTM campaign, channel) of the web sessions started in date_range (top limit by sessions,
    default 50): visitors, sessions, bounce rate, sessions with a goal and their rate, plus the conversions and
    revenue that `model` (default last_non_direct, see attribution.report) credits to that campaign and
    channel. goals are event names or $pageview path globs; filters and exclude_test_accounts as in
    insights.web; bots are excluded. Campaign null is traffic without utm_campaign.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/campaigns-report"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          date_range: %{from: "-30d"},
          goals: [%{name: "Signup", event: "signup"}]
        },
        output: %{
          kind: "campaigns",
          model: "last_non_direct",
          timezone: "UTC",
          lookback_days: 30,
          rows: [
            %{
              campaign: "spring",
              channel: "Email",
              visitors: 3,
              sessions: 4,
              bounce_rate: 0.25,
              converting_sessions: 1,
              conversion_rate: 0.25,
              conversions: 2,
              revenue: 80.0
            }
          ],
          meta: %{query_ms: 40}
        },
        note: "campaigns of the last 30 days"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Run.run(:campaigns, actor, input, opts, [:model])
end
