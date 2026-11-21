defmodule Ket.Ops.SQL.Input do
  @moduledoc false
  # `sql.query`, `sql.translate`, `sql.download`, `sql.estimate` (`refresh`, `async`, `wait_ms`: sql.query only)
  require OpenApiSpex
  alias Ket.Query.{Ast, Vocab}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SqlQueryInput",
    type: :object,
    properties: %{
      refresh: %Schema{type: :boolean, description: "sql.query: skip the result cache read"},
      async: %Schema{
        type: :boolean,
        description:
          "sql.query: return {status: running, query_id} when not done after wait_ms (poll sql.query_result)"
      },
      wait_ms: %Schema{type: :integer, minimum: 0, maximum: 30_000, default: 5000},
      format: %Schema{type: :string, enum: ["csv", "json"], description: "sql.download only"},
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
  alias Ket.Insights.{Saved, SQL}

  # what Ket.Insights.SQL needs from the Op call: the env, the base database, the secret, test pools

  @doc false
  def opts(actor, opts) do
    boot = Application.get_env(:ket, :boot, [])

    [
      env_id: opts[:target].env_id,
      database: database(boot[:ch_url]),
      secret: boot[:secret_key_base],
      cluster: boot[:ch_cluster],
      request_id: actor.request_id
    ] ++ Keyword.take(opts, [:conn, :admin_conn])
  end

  @doc """
  `opts/2` plus what running a query needs from the project: saved views, group types, cohort names, the env's
  inferred property types, its `config_version` (cache key) and the caller for the history.
  """
  def run_opts(actor, opts) do
    t = opts[:target]
    base = opts(actor, opts)

    base ++
      [
        views: Saved.views(t.project_id),
        group_types: Ket.Groups.type_indexes(t.project_id),
        cohorts: Enum.map(Ket.Cohorts.list(t.project_id), &%{id: &1.id, name: &1.name}),
        prop_types: SQL.prop_types(base),
        config_version: t.env.config_version,
        history: %{actor_kind: actor.kind, actor_id: actor.id}
      ]
  end

  @doc false
  def input(input),
    do: input |> Ket.Op.params() |> Map.drop([:refresh, :async, :wait_ms, :format])

  # the database `Ket.CH.Migrator` created for the URL's path (`KET_CH_URL`); `ket` when the URL names none
  defp database(url) do
    case url && URI.parse(url).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end
end
