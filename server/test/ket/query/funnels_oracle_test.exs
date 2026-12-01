defmodule Ket.Query.FunnelsOracleTest do
  # The funnel-fold oracle (11 §8): hand-checked cases, then a differential test of the fold the funnel compiler
  # emits (`Ket.Query.Funnels.fold_sql/2`) against the oracle on 200 generated funnels, on each backend.
  use Ket.AnalyticsCase

  alias Ket.Query.Funnels
  alias Ket.Query.Funnels.Oracle
  alias Ket.QueryFixture, as: F

  @ordered %{order: "ordered", window_ms: 1_000, exclusions: []}

  setup_all do
    %{conn: F.read_conn()}
  end

  describe "oracle" do
    test "ordered: steps in order within the inclusive window, other events in between" do
      assert Oracle.fold([{0, 1}, {300, 0}, {600, 2}, {1_000, 4}], 3, @ordered) ==
               {3, [0, 600, 1_000]}

      assert Oracle.fold([{0, 1}, {1_001, 2}], 2, @ordered) == {1, [0]}
      assert Oracle.fold([{0, 2}, {10, 1}], 2, @ordered) == {1, [10]}
      assert Oracle.fold([], 2, @ordered) == {0, []}
    end

    test "a newer first step restarts the live attempt; reached keeps the furthest" do
      # the restart at 900 replaces level 1 only: the attempt from 0 still goes on from level 2
      assert Oracle.fold([{0, 1}, {500, 2}, {900, 1}, {1_000, 4}], 3, @ordered) ==
               {3, [0, 500, 1_000]}

      assert Oracle.fold([{0, 1}, {900, 1}, {1_200, 2}], 2, @ordered) == {2, [900, 1_200]}
    end

    test "strict: any other event breaks the live attempt" do
      strict = %{@ordered | order: "strict"}
      assert Oracle.fold([{0, 1}, {100, 0}, {200, 2}], 2, strict) == {1, [0]}
      assert Oracle.fold([{0, 1}, {200, 2}], 2, strict) == {2, [0, 200]}
    end

    test "an exclusion breaks only the levels it spans" do
      f = %{@ordered | exclusions: [%{from_step: 1, to_step: 2}]}
      # bit 3 = the exclusion: between step 1 and step 2 it kills the live attempt at level 2
      assert Oracle.fold([{0, 1}, {100, 2}, {200, 8}, {300, 4}], 3, f) == {2, [0, 100]}
      # before step 1 it spans nothing live
      assert Oracle.fold([{0, 1}, {50, 8}, {100, 2}, {300, 4}], 3, f) == {3, [0, 100, 300]}
      assert Oracle.excl_mask(2, f.exclusions, 3) == 8
      assert Oracle.excl_mask(1, f.exclusions, 3) == 0
    end

    test "same-millisecond events count in step order" do
      assert Oracle.fold([{0, 2}, {0, 1}], 2, @ordered) == {2, [0, 0]}
      # one event matching both steps does only one of them
      assert Oracle.fold([{0, 3}], 2, @ordered) == {1, [0]}
      assert Oracle.fold([{0, 1}, {0, 3}], 2, @ordered) == {2, [0, 0]}
    end

    test "generation is deterministic and the JSON carries what a golden runner needs" do
      a = Oracle.generate(7, 5)
      assert a == Oracle.generate(7, 5)
      [first | _] = Jason.decode!(Oracle.to_json(a))

      assert Map.keys(first) |> Enum.sort() ==
               ~w(events excl_masks exclusions level n order times window_ms)
    end
  end

  describe "differential" do
    test "the compiled fold matches the oracle on 200 generated funnels", %{conn: conn} do
      for {fx, i} <- Enum.with_index(Oracle.generate(192, 200)) do
        assert run(conn, fx) == fx.expected, "funnel #{i}: #{inspect(fx)}"
      end
    end
  end

  defp run(conn, %{events: evs, n: n, funnel: f}) do
    list =
      Enum.map_join(Enum.sort(evs), ", ", fn {t, m} -> "(toUInt64(#{t}), toUInt32(#{m}))" end)

    # DuckDB's list of unnamed structs has no type name to cast to; its elements are typed already
    evs =
      if Ket.Analytics.name() == :duckdb,
        do: "[#{list}]",
        else: "CAST([#{list}], 'Array(Tuple(UInt64, UInt32))')"

    sql = """
    SELECT level, if(level = 0, [], st[level].2) AS times FROM (
      SELECT st, arrayCount(c -> notEmpty(c.2), st) AS level FROM (
        SELECT #{Funnels.fold_sql(f, n)} AS st
        FROM (SELECT #{evs} AS evs)
      )
    )
    """

    {:ok, %{rows: [[level, times]]}} = Ket.Analytics.query({sql, %{}}, conn: conn)
    {level, times}
  end
end
