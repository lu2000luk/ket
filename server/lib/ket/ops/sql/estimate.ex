defmodule Ket.Ops.SQL.Estimate do
  @moduledoc "Op `sql.estimate`: what a query would read, from ClickHouse's `EXPLAIN ESTIMATE`, env-scoped."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlEstimateOutput",
      type: :object,
      properties: %{
        rows: %Schema{type: :integer, description: "rows in the granules the query would read"},
        marks: %Schema{type: :integer, description: "granules (8192 rows each at most)"},
        parts: %Schema{type: :integer},
        sql: %Schema{type: :string}
      },
      required: [:rows, :marks, :parts]
    })
  end

  use Ket.Op,
    name: "sql.estimate",
    summary: "Estimate what a SQL query reads",
    description: """
    Translates a sql.query input and asks ClickHouse (EXPLAIN ESTIMATE, as the environment's own user) how many
    rows, granules and parts it would read, without running it: a cost check before a big query. The figures are
    totals over the environment's data only (no table names); a query that cannot be estimated returns
    query_failed with ClickHouse's message.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Ket.Ops.SQL.Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/estimate"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "SELECT count() FROM events WHERE timestamp >= now() - INTERVAL 90 DAY"
        },
        output: %{
          rows: 1_200_000,
          marks: 150,
          parts: 4,
          sql: "SELECT ... FROM ket.events WHERE env_id = {env:UUID} ..."
        },
        note: "how much does 90 days read"
      }
    ]

  @impl true
  def run(actor, input, opts), do: SQL.estimate(Common.input(input), Common.run_opts(actor, opts))
end
