defmodule Ket.Ops.SQL.Translate do
  @moduledoc "Op `sql.translate` (02 §10.7, §15): the ClickHouse SQL a KetQL query becomes, without running it."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlTranslateOutput",
      type: :object,
      properties: %{
        sql: %Schema{type: :string},
        params: %Schema{type: :object, description: "bound parameter values, by name"},
        referenced_views: %Schema{type: :array, items: %Schema{type: :string}}
      },
      required: [:sql, :params, :referenced_views]
    })
  end

  use Ket.Op,
    name: "sql.translate",
    summary: "Translate KetQL to ClickHouse SQL",
    description: """
    Returns the ClickHouse SQL, the bound parameters and the views a `sql.query` input would run, without running
    it (the SQL editor's side panel). Same input and checks as `sql.query`; raw `clickhouse` queries come back
    unchanged.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Ket.Ops.SQL.Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/translate"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "SELECT user.properties.plan, count() FROM events GROUP BY 1"
        },
        output: %{
          sql: "SELECT up.plan, count() FROM ket.events LEFT JOIN ...",
          params: %{"env" => "0195a8e0-4a7b-7c3d-8e9f-0a1b2c3d4e5f"},
          referenced_views: ["events", "user_properties_latest"]
        },
        note: "the user-property join KetQL inserts"
      }
    ]

  @impl true
  def run(actor, input, opts),
    do: SQL.translate(Common.input(input), Common.run_opts(actor, opts))
end
