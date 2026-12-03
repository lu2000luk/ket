defmodule Ket.Ops.SQL.Build do
  @moduledoc "Op `sql.build` (15 §7.4): the visual query builder's state as canonical KetQL plus the backend's SQL."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias Ket.Query.Builder
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.SQL.Input, as: QueryInput

    OpenApiSpex.schema(%{
      title: "SqlBuildInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        state: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the builder state: source, joins, columns, filters, summarize, sort, limit, viz (15 §7.2)"
        },
        variables: QueryInput.schema().properties.variables
      },
      required: [:env_id, :state],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlBuildOutput",
      type: :object,
      properties: %{
        query: %Schema{
          type: :string,
          description: "canonical KetQL (sql.query with dialect ketql)"
        },
        state: %Schema{type: :object, description: "the state as checked and normalized"},
        sql: %Schema{type: :string, description: "the SQL the active analytics backend runs"},
        params: %Schema{type: :object, description: "bound parameter values, by name"},
        referenced_views: %Schema{type: :array, items: %Schema{type: :string}},
        relations: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "joins offered on the source: [{id, name, label, kind, to, key}]"
        }
      },
      required: [:query, :state, :sql, :params, :referenced_views, :relations]
    })
  end

  use Ket.Op,
    name: "sql.build",
    summary: "Build KetQL from a query builder state",
    description: """
    Prints the visual query builder's state as canonical KetQL (one clause per line) and returns the SQL the active
    analytics backend would run, without running it. State: `source` (a ket_sql view), `joins` (relations by id:
    `events.user`, `events.session`, `events.group` with `type`, aggregated `users.events` with measures and
    `within`), `columns` (`{ref, as}` or `{formula, as}`), `filters` (`{all|any: [...]}` of `{ref, op, value}`,
    nested 3 deep; ops by type: text eq neq contains starts_with ends_with regex in nin is_set, number gt gte lt lte
    between, time in_last before after on this in_range, boolean is_true is_false, arrays has has_any, user
    in_cohort), `summarize` (`measures` count count_if uniq sum avg min max median p75 p90 p95 p99, `group_by`,
    `bucket` {ref, unit, tz}, `having`), `sort`, `limit` (≤ 10000). Refs: `events.timestamp`,
    `events.properties.plan`, `user.properties.country`, output names. Errors name the failing path.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/build"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          state: %{
            source: "events",
            filters: %{all: [%{ref: "events.event", op: "eq", value: "purchase"}]},
            summarize: %{
              measures: [%{fn: "count"}],
              bucket: %{ref: "events.timestamp", unit: "day"}
            },
            limit: 100
          }
        },
        output: %{
          query:
            "SELECT toStartOfDay(events.timestamp) AS day, count() AS count\nFROM events\n" <>
              "WHERE events.event = 'purchase'\nGROUP BY toStartOfDay(events.timestamp)\nLIMIT 100",
          state: %{
            source: "events",
            filters: %{all: [%{ref: "events.event", op: "eq", value: "purchase"}]},
            summarize: %{
              measures: [%{fn: "count"}],
              bucket: %{ref: "events.timestamp", unit: "day"}
            },
            limit: 100
          },
          sql: "SELECT toStartOfDay(events.timestamp) AS day, count() AS count FROM events ...",
          params: %{},
          referenced_views: ["events"],
          relations: [
            %{id: "events.user", name: "user", label: "their user", kind: "sugar", to: "users"}
          ]
        },
        note: "purchases per day"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    p = Ket.Op.params(input)

    with {:ok, state} <- Builder.cast(p.state),
         {:ok, query} <- Builder.build(state),
         {:ok, t} <-
           SQL.translate(
             %{query: query, variables: p[:variables] || stub_variables()},
             Common.run_opts(actor, opts)
           ) do
      {:ok,
       %{
         query: query,
         state: state,
         sql: t.sql,
         params: t.params,
         referenced_views: t.referenced_views,
         relations: Builder.relations(state["source"])
       }}
    end
  end

  # the SQL shown for a state with dashboard variables and none given: the last 7 days
  defp stub_variables do
    today = Date.utc_today()

    %{
      date_from: Date.to_iso8601(Date.add(today, -7)),
      date_to: Date.to_iso8601(today),
      filters: []
    }
  end
end
