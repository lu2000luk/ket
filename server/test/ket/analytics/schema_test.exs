defmodule Ket.Analytics.SchemaTest do
  # The compile-time table specs (11 §6.1) against what other code already knows about the tables.
  use ExUnit.Case, async: true

  alias Ket.Analytics.Schema
  alias Ket.Compliance.DSR.CH, as: DSR
  alias Ket.Ingest.Rows

  test "every table of the migrations, with the DSR headers DSR.CH reads" do
    assert Enum.sort(Schema.tables()) == DSR.headers() |> Map.keys() |> Enum.sort()

    for {table, header} <- DSR.headers() do
      case {header, Schema.table(table).dsr} do
        {{:subject, cols}, {:subject, cols2, _mode}} -> assert cols == cols2, table
        {{:exempt, why}, {:exempt, why2}} -> assert why == why2, table
        other -> flunk("#{table}: #{inspect(other)}")
      end
    end
  end

  test "the columns the ingest writers send, in order, with their types (JSON is sent as text)" do
    for table <- Rows.tables() do
      assert Schema.columns(table) == Rows.columns(table), "#{table} columns"

      for {sent, declared} <- Enum.zip(Rows.types(table), Schema.types(table)) do
        # the DDL may space an Enum8 differently from Rows
        assert squash(sent) == squash(declared) or
                 (sent == "String" and String.starts_with?(declared, "JSON")),
               "#{table}: #{sent} vs #{declared}"
      end
    end
  end

  test "ALTER TABLE changes, TTLs, engines and keys" do
    events = Schema.table(:events)
    # 0095 adds app_namespace AFTER app_build
    names = Enum.map(events.columns, & &1.name)
    assert Enum.at(names, Enum.find_index(names, &(&1 == "app_build")) + 1) == "app_namespace"
    assert events.engine == "ReplacingMergeTree"
    assert events.partition_by == "toYYYYMM(ts)"
    assert events.order_by =~ "env_id, event"
    # 0175 replaced the TTL
    assert events.ttl =~ "least("
    assert events.sql_exposed == true

    # 0068 MODIFY COLUMN
    assert Enum.find(Schema.table(:flag_exposures).columns, &(&1.name == "experiment_id")).type ==
             "SimpleAggregateFunction(max, UUID)"

    # 0066 ADD COLUMN with a codec, 0235 ADD COLUMN trace_id last
    assert List.last(Schema.columns(:crash_occurrences)) == "trace_id"
    assert "payload" in Schema.columns(:crash_occurrences)

    overrides = Schema.table(:user_id_overrides)
    assert overrides.engine_args == "version, is_deleted"
    assert Enum.find(overrides.columns, &(&1.name == "squashed")).default == "0"

    dist = Schema.table(:events_dist)
    assert dist.cluster_only and dist.engine == "Distributed"
    # `AS events` copies the columns events had when 0002 created it
    assert Enum.take(Enum.map(dist.columns, & &1.name), 3) == ~w(env_id ts event)
    assert_raise ArgumentError, fn -> Schema.columns(:nope) end
  end

  test "the 13 materialized views with their source and target" do
    mvs = Schema.rollups()
    assert length(mvs) == 14
    assert %{source: "events", target: "users"} = Enum.find(mvs, &(&1.name == "users_mv"))
    for mv <- mvs, do: assert(Schema.table(mv.target), mv.name)
  end

  test "a compiled spec is current with the migration directory (new files trigger a recompile)" do
    refute Schema.__mix_recompile__?()
  end

  defp squash(type), do: String.replace(type, ~r/\s+/, "")
end
