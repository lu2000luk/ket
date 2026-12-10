defmodule Ket.Krm.ReadGoldenTest do
  # #552 (26 §12.2, §12.3, 11 §8): the KRM read and rollup statements per analytics dialect, pinned in
  # test/support/golden/<dialect>/krm (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the tests (R-25), so
  # its goldens are its proof; ClickHouse and DuckDB also run them in Ket.Krm.StorageTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Krm.{Read, Rollup}
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-000000000001"
  @mon "00000000-0000-0000-0000-000000000002"
  @range {1_796_464_800_000, 1_796_468_400_000}

  defp check(name, fun) do
    Golden.check!("krm", name, fn -> [fun.()] end)

    sql =
      Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), fun.().sql) end)

    assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
           "#{inspect(name)}: no Doris equivalent"
  end

  test "query routing reads: raw samples and rollups, with and without a monitor" do
    ctx = %{env: @env, db: "ket", metric: "system.cpu.utilization", monitor: nil}
    check(:read_raw, fn -> Read.statement(0, @range, ctx) end)
    check(:read_1h, fn -> Read.statement(3600, @range, %{ctx | monitor: @mon}) end)
  end

  test "series catalog (#556 alert pickers): metric names, one metric's label sets" do
    envs = [@env, @mon]
    check(:catalog_names, fn -> Read.catalog_statement(envs, nil, "ket") end)

    check(:catalog_labels, fn ->
      Read.catalog_statement([@env], "system.cpu.utilization", "ket")
    end)
  end

  test "label values of a metric from the series catalog (#558)" do
    check(:series_labels, fn ->
      Read.labels_statement(%{env: @env, db: "ket", metric: "jvm.memory.used"})
    end)
  end

  test "rollup pages: raw and rollup sources, a monitor's re-roll, the keyset cursor" do
    ctx = %{db: "ket", filter: nil}

    cursor = %{
      "c_env" => @env,
      "c_mon" => @mon,
      "c_metric" => "m",
      "c_hash" => 42,
      "c_ts" => 1_796_464_800_000
    }

    check(:rollup_raw, fn -> Rollup.statement(0, @range, ctx, nil) end)
    check(:rollup_1m_cursor, fn -> Rollup.statement(60, @range, ctx, cursor) end)
    check(:reroll_raw, fn -> Rollup.statement(0, @range, %{ctx | filter: {@env, @mon}}, nil) end)
  end
end
