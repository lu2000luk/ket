defmodule Ket.Ops.SQL.Download do
  @moduledoc "Op `sql.download` (02 §10.7.4: full results go through export): a query's result as CSV or JSON."

  alias Ket.Insights.SQL
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SqlDownloadOutput",
      type: :object,
      properties: %{
        format: %Schema{type: :string, enum: ["csv", "json"]},
        content_type: %Schema{type: :string},
        content: %Schema{
          type: :string,
          description: "CSV with a header row, or JSON {columns, rows}"
        },
        rows: %Schema{type: :integer},
        truncated: %Schema{type: :boolean, description: "more than 99999 rows: the first 99999"},
        sql: %Schema{type: :string}
      },
      required: [:format, :content, :rows, :truncated]
    })
  end

  use Ket.Op,
    name: "sql.download",
    summary: "Download a SQL query's result",
    description: """
    Runs a sql.query input (same checks, same environment ClickHouse user and isolation) and returns the whole
    result as `format` csv (RFC 4180, header row) or json ({columns, rows}): up to 99999 rows (`truncated` past
    that) within 16 MiB of result data (larger results fail with query_limit; use exports.create for bulk
    data). CSV text cells starting with = + - @ tab or CR get a leading ' (spreadsheet formula defusing). Needs
    pii:read too. Not cached; recorded in sql.history and the audit log (read:sql.download, query hash; written by
    Common.audit, so no audit_read flag).
    """,
    permission: "sql:read",
    scope: :environment,
    input: Ket.Ops.SQL.Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/download"},
    risk: :read,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          query: "SELECT user_id, count() AS n FROM events GROUP BY user_id",
          format: "csv"
        },
        output: %{format: "csv", content_type: "text/csv", content: "user_id,n
u_1,12
u_2,7
", rows: 2, truncated: false, sql: "SELECT ... FROM ket.events WHERE env_id = {env:UUID} ..."},
        note: "events per user as CSV"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- Common.rows_allowed(actor, opts[:target]) do
      o = Keyword.put(Common.run_opts(actor, opts), :op, "sql.download")
      q = Common.input(input)
      Common.audit(actor, opts, "sql.download", q, SQL.download(q, o, input.format || "csv"))
    end
  end
end
