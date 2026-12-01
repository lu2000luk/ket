defmodule Ket.Ops.SQL.Query do
  @moduledoc "Op `sql.query` (02 §10.7, §15): runs a KetQL or raw ClickHouse query on one environment."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlQueryOutput",
      type: :object,
      properties: %{
        columns: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{name: %Schema{type: :string}, type: %Schema{type: :string}}
          },
          description: "result columns with their ClickHouse types"
        },
        rows: %Schema{
          type: :array,
          items: %Schema{type: :array, items: %Schema{}},
          description: "row values, ClickHouse JSON encoding"
        },
        sql: %Schema{
          type: :string,
          description: "the ClickHouse SQL that ran (before the outer LIMIT)"
        },
        meta: %Schema{
          type: :object,
          description: "query_id, query_ms, rows_read, bytes_read, row_limit, truncated"
        }
      },
      required: [:columns, :rows, :sql, :meta]
    })
  end

  use Ket.Op,
    name: "sql.query",
    summary: "Run a SQL (KetQL) query",
    description: """
    Runs one SELECT on the environment's `ket_sql` views (`events`, `events_all` with bots, `sessions`, `users`,
    `user_properties_latest`, `user_kv_latest`, `user_event_counts`, `user_devices`, `groups`, `cohort_members`,
    `crashes`, `feedback`, `ai_requests`, `flag_exposures`, `behavior_vectors`); `sql.schema` lists their columns.
    `dialect: "ketql"` (default) is ClickHouse SQL plus sugar: `properties.$os`, `properties.plan`, `user.properties.plan`,
    `user.kv.key`, `session.duration`, `groups.<type>.properties.key`, `inCohort('coh_...')`, `'usr_...'` ids, and
    `{date_from}`/`{date_to}`/`{interval}`/`{filters}` (any filter scope) from `variables`, the project's saved
    SQL views by name. The analytics backend's own dialect (`clickhouse`, `duckdb`, `doris`) runs the SQL unchanged. Bind
    values as `{name:Type}` parameters with `params`. No SETTINGS, FORMAT, INTO OUTFILE or EXPLAIN; at most 10000 rows come back (`meta.truncated`;
    sql.download for more). Cached 60 s (`refresh`); `async` returns a query_id for sql.query_result when slow.
    Needs pii:read too (values are unmasked); audited by query hash.
    Errors: `invalid_input` with `details.line`/`column`, or `query_failed` with ClickHouse's message.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Ket.Ops.SQL.Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query:
            "SELECT properties.$os AS os, count() AS n FROM events WHERE timestamp >= now() - INTERVAL 7 DAY GROUP BY os ORDER BY n DESC"
        },
        output: %{
          columns: [%{name: "os", type: "String"}, %{name: "n", type: "UInt64"}],
          rows: [["iOS", 512], ["Android", 300]],
          sql: "SELECT ... FROM ket.events WHERE env_id = {env:UUID} ...",
          meta: %{
            query_id: "9f2c",
            query_ms: 31,
            rows_read: 812,
            bytes_read: 40_960,
            row_limit: 10_000,
            truncated: false
          }
        },
        note: "events per OS, last 7 days"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Common.rows_allowed(actor, opts[:target]) do
      o =
        Common.run_opts(actor, opts) ++ [cache: if(input.refresh, do: :refresh, else: true)]

      q = Common.input(input)

      res =
        if input.async,
          do: SQL.run_async(q, o, input.wait_ms || 5000),
          else: SQL.run(q, o)

      case Common.audit(actor, opts, "sql.query", q, res) do
        {:running, id} -> {:ok, %{status: "running", query_id: id}}
        other -> other
      end
    end
  end
end
