defmodule Ket.Ops.Attribution.LandingPages do
  @moduledoc "Op `landing_pages.report` (05 §13.3): entry page by channel with goal conversion."

  alias Ket.Ops.Attribution.Run
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LandingPagesReportInput",
      type: :object,
      properties: Run.properties(),
      required: [:env_id, :date_range, :goals],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LandingPagesReportOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        timezone: %Schema{type: :string},
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "page (entry pathname), channel, visitors, sessions, bounce_rate, converting_sessions, conversion_rate"
        },
        meta: %Schema{type: :object}
      },
      required: [:kind, :rows, :meta]
    })
  end

  use Ket.Op,
    name: "landing_pages.report",
    summary: "Landing pages report",
    description: """
    One row per (entry page, channel) of the web sessions started in date_range (top limit by sessions, default
    50): visitors, sessions, bounce rate, sessions with a goal and the conversion rate. goals are event names
    or $pageview path globs; filters and exclude_test_accounts as in insights.web; bots are excluded.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/landing-pages-report"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          date_range: %{from: "-7d"},
          goals: [%{name: "Signup", event: "signup"}]
        },
        output: %{
          kind: "landing_pages",
          timezone: "UTC",
          rows: [
            %{
              page: "/pricing",
              channel: "Organic Search",
              visitors: 40,
              sessions: 44,
              bounce_rate: 0.3,
              converting_sessions: 6,
              conversion_rate: 0.136
            }
          ],
          meta: %{query_ms: 30}
        },
        note: "landing pages of the last week"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Run.run(:landing_pages, actor, input, opts, [])
end
