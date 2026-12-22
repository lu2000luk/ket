defmodule Ket.Ops.Insights.Web do
  @moduledoc "Op `insights.web` (02 §1, §10.4): the web analytics dashboard tiles of one environment."

  alias Ket.{Insights, Op, Tenancy}
  alias Ket.Integrations.Imports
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
        Map.merge(@web.properties, %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          refresh: %Schema{
            type: :boolean,
            nullable: true,
            description: "Skip the result cache read and store the new result (default false)"
          }
        }),
      required: [:env_id | @web.required],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Web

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
            "pages, outbound_links, not_found_pages and the session tables " <>
              Enum.join(Web.dims(), ", ")
        },
        vitals: %Schema{type: :object, description: "lcp, inp, cls, fcp, ttfb percentiles; pages"},
        engagement: %Schema{type: :object, description: "scroll depth and time on page; pages"},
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
    Web analytics of one environment over `date_range` (as in `insights.query`): `overview` (visitors,
    pageviews, sessions, bounce rate, avg session duration s), `series` per `interval`, `tables` of the top
    `limit` (default 10): pages, outbound links, 404 pages (title has 404 / not found) and per session entry
    and exit page, referrer, channel type, UTM source/medium/campaign/content/term, device, browser, OS, screen
    size, country, region, city, language, hostname; `vitals` (LCP INP CLS FCP TTFB p50-p99, ratings, per
    page) and `engagement` (scroll depth, time on page). Visitors are merged users. `filters` (insight
    filters, `$channel_type` too) and `path_prefix` select the events of every tile. `goals` (event or path
    glob) add conversions to the overview and session tables. `bots`: exclude/include/only.
    `compare: "previous_period"` repeats every tile for the previous period. `sections` computes only those
    parts. `refresh` skips the cache.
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
      input |> Op.params() |> Map.drop([:env_id, :refresh]),
      # `:canon_fn`: tests migrate their own function name
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        cache: if(input.refresh, do: :refresh, else: true),
        group_types: Ket.Groups.type_indexes(target.project_id),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: Query.database(),
        request_id: actor.request_id
      )
      |> Keyword.merge(Imports.query_opts(target, input.source))
    )
  end
end
