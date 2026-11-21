defmodule Ket.Ops.SQL.Input do
  @moduledoc false
  # `sql.query` and `sql.translate`
  require OpenApiSpex
  alias Ket.Query.{Ast, Vocab}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SqlQueryInput",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      query: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 65_536,
        description: "one SELECT (or WITH … SELECT)"
      },
      dialect: %Schema{
        type: :string,
        enum: ["ketql", "clickhouse"],
        description:
          "`ketql` (default: ClickHouse SQL plus sugar) or `clickhouse` (raw, unchanged)"
      },
      params: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "values of the query's `{name:Type}` parameters (strings, numbers, booleans or lists)"
      },
      variables: %Schema{
        type: :object,
        description:
          "dashboard variables for KetQL `{date_from}`, `{date_to}`, `{interval}`, `{filters}`",
        properties: %{
          date_from: %Schema{type: :string, description: "ISO 8601 date or datetime"},
          date_to: %Schema{type: :string, description: "ISO 8601 date or datetime"},
          interval: %Schema{type: :string, enum: Vocab.intervals()},
          filters: %Schema{type: :array, items: Ast.Filter.schema(), maxItems: 20}
        },
        additionalProperties: false
      }
    },
    required: [:env_id, :query],
    additionalProperties: false
  })
end

defmodule Ket.Ops.SQL.Common do
  @moduledoc false
  # what Ket.Insights.SQL needs from the Op call: the env, the base database, the secret, test pools

  @doc false
  def opts(actor, opts) do
    boot = Application.get_env(:ket, :boot, [])

    [
      env_id: opts[:target].env_id,
      database: database(boot[:ch_url]),
      secret: boot[:secret_key_base],
      request_id: actor.request_id
    ] ++ Keyword.take(opts, [:conn, :admin_conn])
  end

  @doc false
  def input(input), do: Ket.Op.params(input)

  # the database `Ket.CH.Migrator` created for the URL's path (`KET_CH_URL`); `ket` when the URL names none
  defp database(url) do
    case url && URI.parse(url).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
