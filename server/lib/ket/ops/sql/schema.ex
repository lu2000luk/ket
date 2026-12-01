defmodule Ket.Ops.SQL.Schema do
  @moduledoc "Op `sql.schema` (02 §10.7.1, §15): the environment's SQL views and columns for editor completion."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlSchemaInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlSchemaOutput",
      type: :object,
      properties: %{
        views: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{name, columns: [{name, type}]}]"
        },
        properties: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{scope: event | user, key, type}] inferred from recent data"
        },
        group_types: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{name, index}]"
        },
        cohorts: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{id, name}] for inCohort"
        },
        dialect: %Schema{
          type: :string,
          description:
            "the analytics backend's raw dialect (clickhouse, duckdb or doris); column types use its names"
        }
      },
      required: [:views, :properties]
    })
  end

  use Ket.Op,
    name: "sql.schema",
    summary: "List the SQL editor's views",
    description: """
    Lists the views `sql.query` can read in this environment and their columns with ClickHouse types, the event
    and user property keys with their inferred types (what `properties.<key>` and `user.properties.<key>` cast
    to), the project's group types and the cohort names `inCohort` takes, for editor completion and for writing
    queries; `dialect` names the backend's raw SQL dialect (the editor offers it beside ketql). sql.column_values
    gives sample values of a column.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/schema"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          views: [
            %{
              name: "events",
              columns: [
                %{name: "event", type: "String"},
                %{name: "timestamp", type: "DateTime64(3)"}
              ]
            }
          ],
          properties: [],
          dialect: "clickhouse"
        },
        note: "views and columns"
      }
    ]

  @impl true
  def run(actor, _input, opts) do
    t = opts[:target]

    with {:ok, out} <-
           SQL.schema(
             Common.opts(actor, opts) ++
               [
                 group_types: Ket.Groups.type_indexes(t.project_id),
                 cohorts: Enum.map(Ket.Cohorts.list(t.project_id), &%{id: &1.id, name: &1.name})
               ]
           ),
         do: {:ok, Map.put(out, :dialect, to_string(Ket.Analytics.name()))}
  end
end
