defmodule Ket.Analytics.MigrationsParityTest do
  # 11 §6.1: every ClickHouse migration version exists for DuckDB, every table exists with the same columns in the
  # same order and the same `ket:sql_exposed` / `ket:dsr` headers, every rollup has its writer spec, every TTL has
  # a DuckDB predicate. (Doris joins in #196.)
  use ExUnit.Case, async: true

  import Ket.DuckDBFixture, only: [q: 3]

  alias Ket.Analytics.DuckDB.Layout
  alias Ket.Analytics.{Rollups, Schema}

  @ch Path.expand("../../../priv/ch/migrations", __DIR__)
  @duck Path.expand("../../../priv/duckdb/migrations", __DIR__)

  defp files(dir),
    do: dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.map(&Path.basename/1) |> Enum.sort()

  test "every ClickHouse version has a DuckDB file of the same name (30 today)" do
    assert files(@duck) == files(@ch)
    assert length(files(@duck)) >= 30

    for f <- files(@duck) do
      text = File.read!(Path.join(@duck, f))

      assert text =~ "CREATE " or text =~ ~r/\A-- ket:noop \S/,
             "#{f}: neither DDL nor a ket:noop reason"
    end
  end

  test "every table, its columns in ClickHouse order (argMax keys and uniq seeds aside), its headers" do
    ctx = Ket.DuckDBFixture.start()

    stored =
      ctx.duck
      |> q(
        "SELECT table_name, column_name FROM duckdb_columns() WHERE schema_name = 'ket' ORDER BY column_index",
        %{}
      )
      |> Enum.group_by(&hd/1, &List.last/1)

    for t <- Schema.tables(), not Schema.table(t).cluster_only do
      cols = Map.get(stored, t) || flunk("#{t} missing on DuckDB")
      assert Enum.reject(cols, &String.match?(&1, ~r/__(k|seed)\z/)) == Schema.columns(t), t
      assert headers(@duck, t) == headers(@ch, t), "#{t} headers"
    end
  end

  defp headers(dir, table) do
    text = dir |> Path.join("*.sql") |> Path.wildcard() |> Enum.map_join("\n", &File.read!/1)

    case Regex.run(~r/((?:--[^\n]*\n)*)CREATE TABLE IF NOT EXISTS \{database\}\.#{table}\b/, text) do
      [_, block] ->
        block |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/^-- ket:(sql_exposed|dsr)/))

      nil ->
        nil
    end
  end

  test "every materialized view has a writer rollup spec with the same source and target" do
    mvs =
      Schema.rollups() |> Enum.map(&{&1.name, &1.source, &1.target}) |> Enum.uniq() |> Enum.sort()

    specs = Rollups.specs() |> Enum.map(&{&1.name, &1.source, &1.target}) |> Enum.sort()
    assert specs == mvs

    # each spec's columns are its target's (state columns as value + key), so the merge upsert can take them
    for s <- Rollups.specs() do
      target = Layout.layout(Schema.table(s.target))
      names = Enum.map(target.columns, & &1.name)
      out = Keyword.keys(s.group) ++ Keyword.keys(s.aggs)
      assert Enum.all?(out, &(Atom.to_string(&1) in names)), s.name
    end
  end

  test "every TTL renders to a DuckDB predicate that runs" do
    ctx = Ket.DuckDBFixture.start()

    for t <- Schema.tables(), spec = Schema.table(t), spec.ttl && not spec.cluster_only do
      pred = Layout.ttl_expired(spec.ttl)
      refute pred =~ ~r/toDate|toInterval|toDateTime/, "#{t}: #{pred}"

      assert is_list(
               q(ctx.duck, "SELECT count(*) FROM #{t} WHERE #{pred}", %{
                 "now" => DateTime.utc_now()
               })
             ),
             t
    end
  end
end
