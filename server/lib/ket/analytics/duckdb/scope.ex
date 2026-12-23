defmodule Ket.Analytics.DuckDB.Scope do
  @moduledoc """
  A share's scope on DuckDB (`Ket.Analytics.Scope`, 21 §9.1). No users or row policies here, so the filters are in
  views: `ket_shri_<hex>.<table>` is the table with only the rows the share gives, and the SQL editor's views in
  `ket_shr_<hex>` read those instead of the tables. A raw query runs with `database: "ket_shr_<hex>"`, which
  `Ket.Analytics.DuckDB.Editor` holds to the views of that schema; SQL Ket compiled names `ket_shri_<hex>`.
  """
  alias Ket.Analytics.Scope

  @path Path.expand("../../../../priv/duckdb/sql_views/env.sql", __DIR__)
  @external_resource @path
  @template Scope.statements(File.read!(@path))
  # raise when the statements below change
  @layout 1
  @version Scope.hash({@template, @layout})

  def version, do: @version

  @doc "The scope's hex and what queries pass as connection options."
  @spec creds(Scope.t()) :: {String.t(), Scope.creds()}
  def creds(scope) do
    hex = Scope.hex(scope, @version)
    base = "ket_shri_" <> hex
    {hex, %{sql: [database: "ket_shr_" <> hex], query: [], database: base}}
  end

  @doc "Every statement, in order. `database`: the Ket schema."
  @spec ddl(Scope.t(), String.t()) :: [String.t()]
  def ddl(scope, database) do
    hex = Scope.hex(scope, @version)
    base = "ket_shri_" <> hex
    tables = Enum.sort(scope.tables) ++ [{"user_id_overrides", nil}]

    [
      "CREATE SCHEMA IF NOT EXISTS #{base}",
      for({table, filter} <- tables, do: table(table, filter, base, database, scope.env_id)),
      "CREATE SCHEMA IF NOT EXISTS ket_shr_#{hex}",
      for {_, sql} <- Scope.views(@template, Map.keys(scope.tables)) do
        sql
        |> Scope.rename(hex)
        |> String.replace("{database}", base)
        |> String.replace("{env_id}", scope.env_id)
      end
    ]
    |> List.flatten()
  end

  defp table(table, filter, base, database, env_id) do
    where = "env_id = CAST('#{env_id}' AS UUID)" <> if(filter, do: " AND (#{filter})", else: "")
    "CREATE OR REPLACE VIEW #{base}.#{table} AS SELECT * FROM #{database}.#{table} WHERE #{where}"
  end

  @doc false
  def drop_sql(hex),
    do: for(p <- ["ket_shr_", "ket_shri_"], do: "DROP SCHEMA IF EXISTS #{p}#{hex} CASCADE")
end
