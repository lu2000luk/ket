defmodule Ket.Ops.Insights.QueryResult do
  @moduledoc "Op `insights.query_result` (02 §10.5, §15): the state or result of an async `insights.query`."

  alias Ket.Insights.Async
  alias Ket.Ops.Insights.Handle

  use Ket.Op,
    name: "insights.query_result",
    summary: "Get a long insight query's result",
    description: """
    Returns the state of an `insights.query` that was still running when it answered `{status: "running",
    query_id}` (REST 202): `status` running (with `progress`: rows read of the estimated total, elapsed), done
    (`result`, as insights.query returns it), failed (`error`) or cancelled. Results are kept 10 minutes after the
    query ends; an unknown, expired or other environment's query_id is not_found.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Handle.Input,
    output: Handle.Output,
    http: {:get, "/api/v1/environments/:env_id/queries/:query_id"},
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
            kind: "trends",
            interval: "day",
            timezone: "UTC",
            series: [%{label: "view", data: [120, 132], labels: ["2026-03-01", "2026-03-02"]}],
            formula: nil,
            compare: nil,
            meta: %{query_ms: 42, rows_read: 10_000, cached: false}
          }
        },
        note: "poll"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Async.get(input.query_id, Handle.env(opts), :insights)
end

defmodule Ket.Ops.Insights.QueryCancel do
  @moduledoc "Op `insights.query_cancel` (02 §10.5: `DELETE` on the query URL kills the statement)."

  alias Ket.Insights.Async
  alias Ket.Ops.Insights.Handle

  use Ket.Op,
    name: "insights.query_cancel",
    summary: "Cancel a long insight query",
    description: """
    Stops a running async `insights.query` (its ClickHouse statements are killed) and marks it cancelled; a query
    that already ended is returned unchanged.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Handle.Input,
    output: Handle.Output,
    http: {:delete, "/api/v1/environments/:env_id/queries/:query_id"},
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
  def run(_actor, input, opts), do: Async.cancel(input.query_id, Handle.env(opts), :insights)
end
