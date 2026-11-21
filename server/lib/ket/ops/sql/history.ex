defmodule Ket.Ops.SQL.History do
  @moduledoc "Op `sql.history`: the caller's own SQL editor runs in one environment (text only)."

  alias Ket.Insights.SQL.History
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlHistoryInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 100, default: 50},
        before: %Schema{type: :string, description: "`next` of the previous page (`sqh_` id)"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlHistoryOutput",
      type: :object,
      properties: %{
        runs: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{id, query, dialect, status, error_code, duration_ms, rows, ran_at}]"
        },
        next: %Schema{type: :string, nullable: true}
      },
      required: [:runs]
    })
  end

  use Ket.Op,
    name: "sql.history",
    summary: "List your recent SQL queries",
    description: """
    Lists the caller's own sql.query and sql.download runs in this environment, newest first: the query text,
    dialect, status (ok or error with its code), duration and row count; never the results. The latest 500 runs
    per caller are kept. Pass `next` as `before` for older runs.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/sql/history"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          runs: [
            %{
              id: "sqh_01h455vb4pex5vsknk084sn02q",
              query: "SELECT count() FROM events",
              dialect: "ketql",
              status: "ok",
              error_code: nil,
              duration_ms: 31,
              rows: 1,
              ran_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "recent queries"
      }
    ]

  @fields [:id, :query, :dialect, :status, :error_code, :duration_ms, :rows]

  @impl true
  def run(actor, input, opts) do
    limit = input.limit || 50
    runs = History.list(opts[:target].env_id, actor.id || "", limit, input.before)

    {:ok,
     %{
       runs: for(r <- runs, do: r |> Map.take(@fields) |> Map.put(:ran_at, r.inserted_at)),
       next: if(length(runs) == limit, do: List.last(runs).id)
     }}
  end
end
