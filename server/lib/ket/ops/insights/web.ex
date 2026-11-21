defmodule Ket.Ops.Insights.Web do
  @moduledoc "Op `insights.web` (02 §1, §10.4): the web analytics dashboard tiles of one environment."

  alias Ket.{Insights, Op, Tenancy}
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @web Ket.Query.Web.schema()

    OpenApiSpex.schema(%{
      title: "InsightsWebInput",
      type: :object,
      properties:
        Map.put(@web.properties, :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id | @web.required],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsWebOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        interval: %Schema{type: :string},
        timezone: %Schema{type: :string},
        overview: %Schema{
          type: :object,
          description: "visitors, pageviews, sessions, bounce_rate, avg_session_duration (s)"
        },
        series: %Schema{type: :array, items: %Schema{type: :object}},
        tables: %Schema{
          type: :object,
          description:
            "pages, entry_pages, exit_pages, referrers, utm_sources, utm_mediums, utm_campaigns, " <>
              "device_types, browsers, os, countries"
        },
        compare: %Schema{type: :object, nullable: true},
        meta: %Schema{type: :object}
      },
      required: [:kind, :timezone, :overview, :series, :tables, :meta]
    })
  end

  use Ket.Op,
    name: "insights.web",
    summary: "Web analytics dashboard",
    description: """
    The web analytics tiles of one environment over `date_range` (`from`/`to` as in `insights.query`):
    `overview` (visitors, pageviews, sessions, bounce rate, average session duration in seconds), a `series`
    per `interval` bucket (visitors, pageviews, sessions) and `tables` of the top `limit` values (default 10):
    `pages` by pageviews and visitors, and per session entry and exit pages, referring domains, UTM sources,
    mediums and campaigns, device types, browsers, OS and countries with visitors, sessions and bounce rate.
    Visitors are merged users (a cookieless visitor counts once per day). A session belongs to the period it
    started in; it bounces with at most one pageview or screen and under 10 s. `filters` (insight filters)
    select the `$pageview` events, and the sessions with a matching pageview. `compare: "previous_period"`
    adds the previous period's overview and series. `meta.rollup` is `web_hourly` when the hourly rollup
    answered pageviews and visitors (its visitors are not merged).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/web"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", date_range: %{from: "-7d"}},
        output: %{
          kind: "web",
          interval: "day",
          timezone: "UTC",
          overview: %{
            visitors: 310,
            pageviews: 1200,
            sessions: 420,
            bounce_rate: 0.41,
            avg_session_duration: 95
          },
          series: [%{label: "visitors", data: [40, 52]}],
          tables: %{pages: [%{pathname: "/", visitors: 210}]},
          compare: nil,
          meta: %{query_ms: 55}
        },
        note: "web dashboard, last 7 days, daily buckets"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    Insights.web(
      input |> Op.params() |> Map.delete(:env_id),
      # `:canon_fn`: tests migrate their own function name
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        cache: true,
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: Query.database(),
        request_id: actor.request_id
      )
    )
  end
end
