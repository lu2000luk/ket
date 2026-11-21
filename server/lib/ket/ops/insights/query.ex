defmodule Ket.Ops.Insights.Query do
  @moduledoc "Op `insights.query` (02 §15): runs an insight AST on one environment and returns the shaped result."

  alias Ket.{Insights, Op, Tenancy}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Query.Ast
    alias OpenApiSpex.Schema

    @ast Ast.schema()

    OpenApiSpex.schema(%{
      title: "InsightsQueryInput",
      type: :object,
      properties:
        Map.put(@ast.properties, :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id | @ast.required],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsQueryOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        interval: %Schema{type: :string, nullable: true},
        timezone: %Schema{type: :string},
        series: %Schema{type: :array, items: %Schema{type: :object}},
        formula: %Schema{type: :array, items: %Schema{type: :object}, nullable: true},
        compare: %Schema{type: :array, items: %Schema{type: :object}, nullable: true},
        meta: %Schema{
          type: :object,
          description: "query_ms, rows_read, bytes_read, plans, rollup, sampled, cached"
        }
      },
      required: [:kind, :timezone, :series, :meta]
    })
  end

  use Ket.Op,
    name: "insights.query",
    summary: "Run an insight query",
    description: """
    Runs an insight AST (the same JSON the dashboard sends) against one environment's events and returns the
    series. Stage 1 supports `kind: "trends"`: `series` (event, `math`, optional `prop`, `filters`, `label`),
    `date_range` (`from`/`to` as relative (`-30d`), a date or a datetime; `timezone` optional, default the
    project's), `interval`, `breakdown`, `formula` over series letters (`A / B`), `compare: "previous_period"`,
    `exclude_bots`, `exclude_test_accounts` (no effect yet: environments have no test-account filters to
    configure), `sampling`. Each series returns `data` buckets with `value`, plus
    `total` for additive maths only (`total`, `sum`). `meta` reports the query time, rows read, the plan
    (`rollup` or `raw`) and the sampling fraction. `kind: "funnel_correlation"` takes a funnel (`series`,
    `funnel`) plus `correlation` and returns the events or property values that go with converting or dropping
    off (`odds_ratio`, `p_value`, user counts). `kind: "stickiness"` returns per series the users by
    number of active `interval` windows in the range (`data: [{intervals, users}]`); `kind: "lifecycle"`
    (one series) returns per window `new`, `returning`, `resurrecting` and `dormant` (negative) users, with
    `incomplete` on the window still running. Invalid queries: `invalid_input` with `details.errors`.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/query"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "trends",
          date_range: %{from: "-30d"},
          interval: "day",
          series: [%{event: "view", math: "unique_users"}]
        },
        note: "daily unique users who viewed, last 30 days"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    ast = input |> Op.params() |> Map.delete(:env_id)

    Insights.run(
      ast,
      Keyword.merge(Keyword.take(opts, [:conn]),
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: database(Application.get_env(:ket, :boot, [])),
        request_id: actor.request_id
      )
    )
  end

  # the database `Ket.CH.Migrator` created for the URL's path (`KET_CH_URL`); `ket` when the URL names none
  defp database(boot) do
    case boot |> Keyword.get(:ch_url) |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
