defmodule Ket.Ops.SQL.ColumnValues do
  @moduledoc "Op `sql.column_values` (schema browser): sample values of a column of the env's SQL views."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlColumnValuesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        view: %Schema{type: :string, maxLength: 64},
        column: %Schema{type: :string, maxLength: 64},
        property: %Schema{
          type: :string,
          maxLength: 128,
          description: "with column `properties`: a JSON key"
        },
        prefix: %Schema{type: :string, maxLength: 200},
        limit: %Schema{type: :integer, minimum: 1, maximum: 100, default: 20}
      },
      required: [:env_id, :view, :column],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlColumnValuesOutput",
      type: :object,
      properties: %{
        values: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{value, count}]"
        }
      },
      required: [:values]
    })
  end

  use Ket.Op,
    name: "sql.column_values",
    summary: "Sample values of a SQL view column",
    description: """
    Returns the most frequent values (as strings, with counts) of one column of one view sql.schema lists, or of
    one key of a view's `properties` JSON column, over the first 100000 rows read, optionally starting with
    `prefix`: for editor completion of literals. Runs as the environment's own ClickHouse user, like sql.query.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/schema/values"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", view: "events", column: "event"},
        output: %{values: [%{value: "$pageview", count: 5400}, %{value: "signup", count: 120}]},
        note: "event names"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Common.rows_allowed(actor, opts[:target]),
         do: SQL.column_values(Ket.Op.params(input), Common.opts(actor, opts))
  end
end
