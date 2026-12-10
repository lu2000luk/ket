defmodule Ket.Analytics.DorisMigrationsTest do
  # The Doris DDL (11 §6.1, §8): one file per ClickHouse version, every ClickHouse table with the same columns and
  # headers (keys first where Doris needs them), DDL goldens of every version, and the rollup statements against
  # the tables they write.
  use ExUnit.Case, async: true
  # writes DDL goldens: `mix ket.golden.update` must run it or it prunes them
  @moduletag :golden

  alias Ket.Analytics.Doris.{Migrator, Rollups}
  alias Ket.Analytics.Schema
  alias Ket.Test.Golden

  @ch Path.expand("../../../priv/ch/migrations", __DIR__)
  @doris Path.expand("../../../priv/doris/migrations", __DIR__)
  @vars %{"database" => "ket", "replication" => "1"}
  @doris_only ~w(user_overrides_map)

  defp names(dir), do: for({v, n, _} <- Migrator.migrations(dir), do: {v, n})

  # %{table => %{columns: [..], key: [..], headers: [..], ddl: text}} from the Doris files
  defp doris_tables do
    for {_, _, file} <- Migrator.migrations(@doris),
        sql <- File.read!(file) |> String.split(~r/;[ \t]*(?:\r?\n|$)/),
        [_, t] <- [Regex.run(~r/CREATE TABLE IF NOT EXISTS \{database\}\.(\w+)/, sql)],
        into: %{} do
      cols = for [_, c] <- Regex.scan(~r/^  `(\w+)`/m, sql), do: c
      [_, key] = Regex.run(~r/^(?:UNIQUE|DUPLICATE|AGGREGATE) KEY \(([^)]*)\)/m, sql)
      key = key |> String.split(",") |> Enum.map(&(&1 |> String.trim() |> String.trim("`")))
      headers = for l <- String.split(sql, "\n"), String.starts_with?(l, "-- ket:"), do: l
      {t, %{columns: cols, key: key, headers: headers, ddl: sql}}
    end
  end

  defp ch_headers do
    for {_, _, file} <- Migrator.migrations(@ch),
        sql <- File.read!(file) |> String.split(~r/;[ \t]*(?:\r?\n|$)/),
        [_, t] <- [Regex.run(~r/CREATE TABLE IF NOT EXISTS \{database\}\.(\w+)/, sql)],
        into: %{},
        do: {t, for(l <- String.split(sql, "\n"), String.starts_with?(l, "-- ket:"), do: l)}
  end

  test "every ClickHouse version has a Doris file with the same name" do
    assert names(@doris) == names(@ch)
    assert length(names(@doris)) == 48
  end

  test "DDL goldens: every Doris version renders to its golden statements" do
    for {v, n, file} <- Migrator.migrations(@doris) do
      stmts = file |> Migrator.file_statements() |> Enum.map(&Migrator.render(&1, @vars))
      text = Enum.map_join(stmts, "\n-- next statement\n", &(&1 <> "\n"))
      Golden.text!("doris", "ddl", "#{String.pad_leading("#{v}", 4, "0")}_#{n}.sql", text)
      # a version without statements says why
      if stmts == [], do: assert(File.read!(file) =~ ~r/^-- ket:noop \S/m, n)
    end
  end

  test "every ClickHouse table exists on Doris with its columns (keys first) and headers" do
    doris = doris_tables()
    headers = ch_headers()

    for t <- Schema.tables(), not Schema.table(t).cluster_only do
      d = Map.fetch!(doris, t)
      ch = Schema.columns(t)
      assert Enum.take(d.columns, length(d.key)) == d.key, "#{t}: key columns first"
      assert d.columns == d.key ++ (ch -- d.key), "#{t}: ClickHouse order after the key"
      assert Enum.sort(d.columns) == Enum.sort(ch), t
      assert d.headers == Map.fetch!(headers, t), "#{t} headers"
    end
  end

  test "Doris-only tables: staging copies of the rollup sources and the canonical-id map" do
    doris = doris_tables()
    extra = Map.keys(doris) -- Schema.tables()

    assert Enum.sort(extra) ==
             Enum.sort(@doris_only ++ Enum.map(Rollups.sources(), &"stage_#{&1}"))

    for source <- Rollups.sources() do
      assert doris["stage_#{source}"].columns == ["_batch", "_at" | Schema.columns(source)]
      assert doris["stage_#{source}"].key == ["_batch", "_at"]
    end
  end

  test "the type mapping of 11 §4.2 on representative columns" do
    ddl = doris_tables()
    assert ddl["events"].ddl =~ "`env_id`              VARCHAR(36) NOT NULL"
    assert ddl["events"].ddl =~ ~r/`properties`\s+VARIANT/
    assert ddl["events"].ddl =~ ~r/`ip`\s+IPV6/
    assert ddl["events"].ddl =~ ~r/UNIQUE KEY \(`env_id`, `ts`, `event`, `uuid`\)/
    assert ddl["event_hourly"].ddl =~ ~r/`users`\s+HLL HLL_UNION NOT NULL/

    assert ddl["users"].ddl =~
             ~r/`last_os`\s+AGG_STATE<max_by\(string NULL, datetime\(3\) NULL\)> GENERIC/

    assert ddl["users"].ddl =~ ~r/`first_seen`\s+DATETIME\(3\) MIN/
    assert ddl["flag_exposures"].ddl =~ ~r/`experiment_id`\s+VARCHAR\(36\) MAX/
    assert ddl["user_id_overrides"].ddl =~ ~s("function_column.sequence_col" = "version")
    assert ddl["script_logs"].ddl =~ ~s("dynamic_partition.start" = "-7")
  end

  test "rollups: the ClickHouse MVs' targets, and statements that name only existing columns" do
    ch = Schema.rollups() |> Enum.map(&{&1.source, &1.target}) |> Enum.uniq() |> Enum.sort()
    mine = for s <- Rollups.sources(), t <- Rollups.targets(s), do: {s, t}
    assert Enum.sort(mine) == Enum.sort(ch ++ [{"user_id_overrides", "user_overrides_map"}])

    doris = doris_tables()

    for source <- Rollups.sources() do
      [copy | rollups] = Rollups.statements("ket", source, Schema.columns(source), "abc")
      assert copy =~ "FROM ket.stage_#{source} AS e WHERE e._batch = 'abc'"

      for sql <- [copy | rollups] do
        [_, t, cols] = Regex.run(~r/INSERT INTO ket\.(\w+) \(([^)]*)\)/s, sql)
        cols = for [_, c] <- Regex.scan(~r/`(\w+)`/, cols), do: c
        assert cols -- doris[t].columns == [], "#{t}: #{inspect(cols -- doris[t].columns)}"
        # every column of the target is written (aggregate state included)
        assert Enum.sort(cols) == Enum.sort(doris[t].columns), t
      end
    end
  end

  test "statements split on `;` at a line end, comments dropped, variables rendered once" do
    assert Migrator.statements("-- c\nA;\n-- ket:noop x\n\nB {database};") == [
             "A",
             "B {database}"
           ]

    assert Migrator.render("x {database}.t", @vars) == "x ket.t"
    assert_raise ArgumentError, fn -> Migrator.render("{nope}", @vars) end
  end
end
