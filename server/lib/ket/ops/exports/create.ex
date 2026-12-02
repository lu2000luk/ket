defmodule Ket.Ops.Exports.Create do
  @moduledoc "Op `exports.create` (02 §12.2): an ad-hoc export of a SQL query or an insight to a file."

  alias Ket.Ops.Exports.Adhoc
  alias Ket.Ops.SQL.Common
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        source: %Schema{
          type: :object,
          properties: %{
            kind: %Schema{type: :string, enum: ["sql", "insight"]},
            query: %Schema{
              description:
                "sql: the query text (as sql.query); insight: the insights.query input without env_id"
            },
            dialect: %Schema{type: :string, enum: ["ketql", "clickhouse", "duckdb"]},
            params: %Schema{type: :object, additionalProperties: true},
            variables: %Schema{type: :object, additionalProperties: true}
          },
          required: [:kind, :query],
          additionalProperties: false
        },
        format: %Schema{
          type: :string,
          enum: ["csv", "jsonl", "parquet", "json"],
          description: "sql: csv, jsonl or parquet; insight: csv (series results) or json"
        },
        filename: %Schema{
          type: :string,
          maxLength: 100,
          description: "download name without extension (default export)"
        }
      },
      required: [:env_id, :source, :format],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.create",
    summary: "Export a query or insight to a file",
    description: """
    Starts an ad-hoc export: a SQL editor query (KetQL or ClickHouse SQL, run as the environment's read-only
    ClickHouse user, so it sees only this environment; also needs sql:read and pii:read) streamed as CSV (raw
    cells, no spreadsheet formula escaping), JSONEachRow or Parquet, or an insight
    result (the insights.query input) as CSV (series results) or JSON. At most 10 million rows. Runs in the
    background: poll exports.get_adhoc, or subscribe a webhook to export.succeeded / export.failed. When it
    succeeds exports.download returns a 24 h download link; the file is kept 7 days.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Adhoc,
    http: {:post, "/api/v1/environments/:env_id/adhoc_exports"},
    risk: :egress,
    toolset: :exports,
    long_running: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          source: %{kind: "sql", query: "SELECT event, count() AS n FROM events GROUP BY event"},
          format: "csv",
          filename: "events-by-name"
        },
        output:
          Adhoc.example(%{
            status: "pending",
            filename: "events-by-name.csv",
            rows: nil,
            bytes: nil,
            expires_at: nil,
            finished_at: nil
          }),
        note: "CSV of a SQL query"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = %{source: input.source, format: input.format, filename: input.filename}

    with :ok <- source_permission(actor, input.source, opts[:target]),
         {:ok, x} <- Ket.Pipelines.create_adhoc(opts[:target], actor, attrs),
         do:
           {:ok, Adhoc.render(x),
            %{format: [nil, input.format], source_kind: [nil, x.source["kind"]]}}
  end

  # the export runs the query, so the caller also needs the permission that runs it directly (as insights.run does)
  defp source_permission(actor, source, target) do
    perm = if source_kind(source) == "insight", do: "insights:read", else: "sql:read"

    cond do
      not Ket.Authz.can?(actor, perm, target) ->
        {:error, Ket.Error.new(:forbidden, "this export needs #{perm}")}

      perm == "sql:read" ->
        Common.rows_allowed(actor, target)

      true ->
        :ok
    end
  end

  defp source_kind(%{kind: k}), do: k
  defp source_kind(%{"kind" => k}), do: k
  defp source_kind(_), do: nil
end
