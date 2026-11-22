defmodule Ket.Ops.SQL.QueryResult do
  @moduledoc "Op `sql.query_result` (02 §10.5 long queries): the state or result of an async `sql.query`."

  alias Ket.Insights.Async
  alias Ket.Ops.Insights.Handle
  alias Ket.Ops.SQL.Common

  use Ket.Op,
    name: "sql.query_result",
    summary: "Get a long SQL query's result",
    description: """
    Returns the state of a `sql.query` that was still running when it answered `{status: "running", query_id}`:
    `status` running (with `progress`: rows read of the estimated total, elapsed), done (`result`, as sql.query
    returns it), failed (`error`) or cancelled. Results are kept 10 minutes after the query ends; an unknown,
    expired or other environment's query_id is not_found.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Handle.Input,
    output: Handle.Output,
    http: {:get, "/api/v1/environments/:env_id/sql/queries/:query_id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query_id: "qry_0123456789abcdef0123456789abcdef"
        },
        output: %{
          query_id: "qry_0123456789abcdef0123456789abcdef",
          status: "done",
          result: %{
            columns: [%{name: "user_id", type: "String"}, %{name: "n", type: "UInt64"}],
            rows: [["u_1", 12], ["u_2", 7]],
            sql: "SELECT ... FROM ket.events WHERE env_id = {env:UUID} ...",
            meta: %{
              query_id: "9f2c",
              query_ms: 31,
              rows_read: 812,
              bytes_read: 40_960,
              row_limit: 10_000,
              truncated: false
            }
          }
        },
        note: "poll"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Common.rows_allowed(actor, opts[:target]),
         do: Async.get(input.query_id, Handle.env(opts), :sql)
  end
end

defmodule Ket.Ops.SQL.QueryCancel do
  @moduledoc "Op `sql.query_cancel` (02 §10.5): stops a running async `sql.query` in ClickHouse."

  alias Ket.Insights.Async
  alias Ket.Ops.Insights.Handle

  use Ket.Op,
    name: "sql.query_cancel",
    summary: "Cancel a long SQL query",
    description: """
    Stops a running async `sql.query` (its ClickHouse statement is killed) and marks it cancelled; a query that
    already ended is returned unchanged.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Handle.Input,
    output: Handle.Output,
    http: {:delete, "/api/v1/environments/:env_id/sql/queries/:query_id"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query_id: "qry_0123456789abcdef0123456789abcdef"
        },
        output: %{query_id: "qry_0123456789abcdef0123456789abcdef", status: "cancelled"},
        note: "stop"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Async.cancel(input.query_id, Handle.env(opts), :sql)
end
