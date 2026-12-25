defmodule Ket.Ops.Insights.Query do
  @moduledoc "Op `insights.query` (02 §15): runs an insight AST on one environment and returns the shaped result."

  alias Ket.{Insights, Op, Tenancy}
  alias Ket.Integrations.Imports
  alias Ket.Ops.Annotations.Include
  alias Ket.Ops.Peering.Calls
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Include
    alias Ket.Query.Ast
    alias OpenApiSpex.Schema

    @ast Ast.schema()

    OpenApiSpex.schema(%{
      title: "InsightsQueryInput",
      type: :object,
      properties:
        Map.merge(@ast.properties, %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          refresh: %Schema{
            type: :boolean,
            description: "Skip the result cache read and store the new result (default false)"
          },
          async: %Schema{
            type: :boolean,
            description:
              "Return {status: running, query_id} (REST 202) when not done after wait_ms; poll insights.query_result"
          },
          wait_ms: %Schema{type: :integer, minimum: 0, maximum: 30_000, default: 5000},
          include: Include.schema()
        }),
      required: [:env_id | @ast.required],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Include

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
          description:
            "query_ms, rows_read, bytes_read, plans, rollup, sampled, cached, computed_at (the query clock of the result)"
        },
        annotations: Include.output()
      },
      required: [:kind, :timezone, :series, :meta]
    })
  end

  use Ket.Op,
    name: "insights.query",
    summary: "Run an insight query",
    description: """
    Runs an insight AST (the same JSON the dashboard sends) against one environment's events. Common fields:
    `kind`, `series` (event, `math`, optional `prop`, `filters`, `label`), `date_range` (`from`/`to` relative like
    `-30d`, a date or a datetime; optional `timezone`), `interval`, `exclude_bots`, `sampling`. Kinds: `trends`
    (`breakdown`, `formula`, `compare`; `data` buckets and `total` for additive maths), `funnel`, `retention`,
    `funnel_correlation` (a funnel plus `correlation`; `odds_ratio`, `p_value`), `stickiness` (users by number of
    active windows), `lifecycle` (one series; `new`, `returning`, `resurrecting`, negative `dormant`), `paths` (no
    `series`; `nodes` and `edges` per level), `time_heatmap` (one series, `$any` = every event; `time_heatmap.axes`
    weekday_hour, monthday_hour, date_hour or calendar, `segments`; per segment `[row, col, value]` cells, totals
    and summary facts). `aggregation_group_type` counts groups, not users. `meta` reports query time, rows read,
    the plan, sampling and `cached`/`computed_at` (`refresh: true` recomputes). Invalid queries: `invalid_input`
    with `details.errors`. Per-kind options are in the input schema.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/query"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "trends",
          date_range: %{from: "-30d"},
          interval: "day",
          series: [%{event: "view", math: "unique_users"}]
        },
        output: %{
          kind: "trends",
          interval: "day",
          timezone: "UTC",
          series: [%{label: "view", data: [120, 132], labels: ["2026-03-01", "2026-03-02"]}],
          formula: nil,
          compare: nil,
          meta: %{query_ms: 42, rows_read: 10_000, cached: false}
        },
        note: "daily unique users who viewed, last 30 days"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Op.params(input)
    ast = Map.drop(params, [:env_id, :refresh, :async, :wait_ms, :include])

    run_opts =
      Keyword.merge(Keyword.take(opts, [:conn, :executor]),
        cache: if(params[:refresh], do: :refresh, else: true),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        group_types: Ket.Groups.type_indexes(target.project_id),
        database: database(),
        request_id: actor.request_id,
        auto_sample: true
      )
      |> Keyword.merge(Imports.query_opts(target, params[:source]))

    result =
      case params do
        %{source: "peer:" <> _ = peer} ->
          Calls.insight(actor, peer, ast, opts)

        %{async: true} ->
          case Insights.run_async(ast, run_opts, params[:wait_ms] || 5000) do
            {:running, id} -> {:ok, %{status: "running", query_id: id}}
            other -> other
          end

        _ ->
          Insights.run(ast, run_opts)
      end

    # 22 §20: the project's annotations over the query's range
    {from, to} = Include.range_of(nil, params[:date_range])

    Include.attach(result, params[:include], target.project_id, %{
      env_id: target.env_id,
      from: from,
      to: to
    })
  end

  @doc "The database `Ket.Analytics.CH.Migrator` created for the URL's path (`KET_CH_URL`); `ket` when the URL names none."
  def database do
    case Application.get_env(:ket, :boot, [])
         |> Keyword.get(:ch_url)
         |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
