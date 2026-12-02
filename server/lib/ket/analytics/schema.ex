defmodule Ket.Analytics.Schema do
  @moduledoc """
  Table specs of the analytics database (11 §6.1), built at compile time from the ClickHouse migrations
  (`priv/ch/migrations`, the source of truth for versions and headers): per table its columns in order (after every
  `ALTER TABLE … ADD/MODIFY/DROP COLUMN`), their logical types (the ClickHouse type names), defaults, the engine
  kind and arguments, partition and sort keys, the TTL (after `MODIFY TTL`), the `-- ket:sql_exposed` and
  `-- ket:dsr` headers, and the migration version that created it. `rollups/0` lists the materialized views
  (source, target). Writers, the Janitor, DSR and `ket migrate` read this instead of hard-coding tables.

  shortcut: the parser knows the DDL shapes the migrations use (one CREATE TABLE per statement, clauses on their own
  lines, `;` at a line end); `analytics_schema_test.exs` checks it against `Ket.Ingest.Rows` and the DSR headers.
  """

  alias Ket.Analytics.Schema.Parser

  @dir Path.expand("../../../priv/ch/migrations", __DIR__)
  @files @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort()
  for f <- @files, do: @external_resource(f)

  # @external_resource only tracks files that existed: recompile when a migration is added or removed
  @doc false
  def __mix_recompile__?,
    do: @dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.sort() != @files

  @type column :: %{
          name: String.t(),
          type: String.t(),
          default: String.t() | nil,
          kind: :plain | :materialized | :alias | :ephemeral
        }
  @type table :: %{
          name: String.t(),
          version: pos_integer,
          columns: [column],
          engine: String.t(),
          engine_args: String.t() | nil,
          partition_by: String.t() | nil,
          order_by: String.t() | nil,
          ttl: String.t() | nil,
          cluster_only: boolean,
          sql_exposed: boolean | nil,
          dsr: {:subject, [String.t()], String.t() | nil} | {:exempt, String.t()} | nil
        }

  {tables, rollups, order} = Parser.parse(@files)
  @tables tables
  @rollups rollups
  @order Enum.reverse(order)

  @doc "Every table name, in creation order."
  @spec tables() :: [String.t()]
  def tables, do: @order

  @doc "The spec of `table`, or nil."
  @spec table(String.t() | atom) :: table | nil
  def table(name), do: Map.get(@tables, to_string(name))

  @doc "The insertable columns of `table` (no MATERIALIZED/ALIAS/EPHEMERAL), in order."
  @spec columns(String.t() | atom) :: [String.t()]
  def columns(name), do: for(c <- table!(name).columns, c.kind == :plain, do: c.name)

  @doc "The logical type of each column of `columns/1`, in the same order."
  @spec types(String.t() | atom) :: [String.t()]
  def types(name), do: for(c <- table!(name).columns, c.kind == :plain, do: c.type)

  @doc "The materialized views: `%{name, source, target, version}`."
  @spec rollups() :: [map]
  def rollups, do: @rollups

  defp table!(name), do: table(name) || raise(ArgumentError, "unknown analytics table #{name}")
end
