defmodule Ket.Ops.Insights.WebLive do
  @moduledoc "Op `insights.web_live` (02 §10.4 [added]): current visitors of one environment."

  alias Ket.{Insights, Op}
  alias Ket.Integrations.Imports
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @live Ket.Query.Web.live_schema()

    OpenApiSpex.schema(%{
      title: "InsightsWebLiveInput",
      type: :object,
      properties:
        Map.put(@live.properties, :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsWebLiveOutput",
      type: :object,
      properties: %{
        minutes: %Schema{type: :integer},
        visitors: %Schema{type: :integer},
        sessions: %Schema{type: :integer},
        pageviews: %Schema{type: :integer},
        pages: %Schema{type: :array, items: %Schema{type: :object}},
        referrers: %Schema{type: :array, items: %Schema{type: :object}},
        countries: %Schema{type: :array, items: %Schema{type: :object}},
        meta: %Schema{type: :object}
      },
      required: [:minutes, :visitors, :pageviews]
    })
  end

  use Ket.Op,
    name: "insights.web_live",
    summary: "Current visitors",
    description: """
    Realtime web analytics of one environment: the merged users (`visitors`) and sessions with any non-bot
    event, and the pageviews, in the last `minutes` (default 5, at most 60), with the top `limit` (default 10)
    pages, referring domains and countries of those pageviews by visitors. Never cached.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/web/live"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          minutes: 5,
          visitors: 4,
          sessions: 4,
          pageviews: 9,
          pages: [%{value: "/", visitors: 3, pageviews: 5}],
          referrers: [%{value: "news.example.com", visitors: 2, pageviews: 2}],
          countries: [%{value: "IT", visitors: 3, pageviews: 6}],
          meta: %{query_ms: 12, rows_read: 800, cached: false}
        },
        note: "visitors in the last 5 minutes"
      },
      %{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", minutes: 30}, note: "last 30 minutes"}
    ]

  @impl true
  def run(actor, input, opts) do
    Insights.web_live(
      input |> Op.params() |> Map.delete(:env_id),
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        env_id: opts[:target].env_id,
        database: Query.database(),
        request_id: actor.request_id
      )
      |> Keyword.merge(Keyword.take(Imports.query_opts(opts[:target]), [:aggregate]))
    )
  end
end
