defmodule Ket.Query.TimeHeatmapCompileTest do
  # The compiled time heatmap statements (15 §3.7): golden SQL per dialect for every axes x measure x aggregate,
  # the planner, validation, and the range and occurrence arithmetic in Elixir. No database.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Query
  alias Ket.Query.TimeHeatmap
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @now ~U[2026-04-10 12:00:00Z]
  @opts [env_id: @env, now: @now]
  # one per SQL shape: count, distinct actors, distinct sessions, -If aggregates and a quantile
  @measures [
    %{"event" => "view"},
    %{"event" => "view", "math" => "unique_users"},
    %{"event" => "view", "math" => "unique_sessions"},
    %{"event" => "buy", "math" => "sum", "prop" => "amount"},
    %{"event" => "buy", "math" => "avg", "prop" => "amount"},
    %{"event" => "buy", "math" => "min", "prop" => "amount"},
    %{"event" => "buy", "math" => "max", "prop" => "amount"},
    %{"event" => "buy", "math" => "p90", "prop" => "amount"}
  ]

  defp ast(over, opts \\ %{}) do
    Map.merge(
      %{
        "kind" => "time_heatmap",
        "date_range" => %{"from" => "-28d", "timezone" => "Europe/Rome"},
        "series" => [%{"event" => "view"}],
        "time_heatmap" => Map.merge(%{"timezone" => "viewer"}, opts)
      },
      over
    )
  end

  defp compile!(group, a, opts \\ @opts) do
    {:ok, [c]} = Golden.check!(group, {a, opts}, fn -> Query.compile(a, opts) end)
    c
  end

  defp error(a) do
    {:error, %Ket.Error{code: :invalid_input} = e} = Query.compile(a, @opts)
    e
  end

  test "golden SQL for every axes x measure x aggregate, on every dialect" do
    for axes <- TimeHeatmap.axes(), agg <- ~w(sum average) do
      opts = %{"axes" => axes, "aggregate" => agg}
      input = {:matrix, axes, agg, @measures, @opts}

      {:ok, cs} =
        Golden.check!("time_heatmap", input, fn ->
          {:ok,
           Enum.flat_map(@measures, fn s ->
             {:ok, cs} = Query.compile(ast(%{"series" => [s]}, opts), @opts)
             cs
           end)}
        end)

      assert length(cs) == length(@measures)

      for c <- cs do
        assert c.kind == :time_heatmap and c.plans == [:raw]
        # average uniques of the hour axes: rows and the grand total per local day (`dd`), no CUBE
        per_day? = c.sql =~ "GROUP BY dd, r"
        assert per_day? == (agg == "average" and axes != "calendar" and c.sql =~ "AS u,")
        assert per_day? or c.sql =~ "GROUP BY CUBE(r, c)"
        assert c.sql =~ "env_id = {env:UUID}"
        assert {:group_by_use_nulls, 1} in c.settings
        refute c.sql =~ @env
        assert agg == "average" == (c.sql =~ "GROUP BY o, r, c")
      end
    end
  end

  test "segments are conditional aggregates of one scan; bots leave the base WHERE when a segment wants them" do
    segs = [
      %{"key" => "all", "label" => "All traffic"},
      %{"key" => "bots", "label" => "Bots", "bots" => "only"},
      %{
        "key" => "ios",
        "filters" => [%{"scope" => "event", "prop" => "$os", "op" => "eq", "value" => "iOS"}]
      }
    ]

    c = compile!("time_heatmap", ast(%{}, %{"segments" => segs}))
    assert c.sql =~ "toFloat64(countIf(k0)) AS s0, toFloat64(countIf(k1)) AS s1"
    assert c.sql =~ "(is_bot = 0) AS k0, (is_bot = 1) AS k1"
    assert length(Regex.scan(~r/FROM ket\.events/, c.sql)) == 1

    only_humans = compile!("time_heatmap", ast(%{}, %{"segments" => [hd(segs), List.last(segs)]}))
    assert only_humans.sql =~ "is_bot = 0\n"
    assert only_humans.sql =~ "(1 = 1) AS k0"
  end

  test "$any reads every event; the rollup serves totals in whole-hour zones only" do
    c = compile!("time_heatmap", ast(%{"series" => [%{"event" => "$any"}]}))
    refute c.sql =~ "event ="
    refute "$any" in Map.values(c.params)

    opts = @opts ++ [rollup_tz_ok: true]
    r = compile!("time_heatmap", ast(%{"series" => [%{"event" => "$any"}]}), opts)
    assert r.plans == [:rollup] and r.sql =~ "FROM ket.event_hourly"
    refute r.sql =~ "event ="

    # Asia/Kolkata (+05:30): hourly UTC buckets are not local hours
    kolkata =
      ast(%{"date_range" => %{"from" => "-7d", "timezone" => "Asia/Kolkata"}}, %{
        "aggregate" => "average"
      })

    k = compile!("time_heatmap", kolkata, @opts ++ [rollup_tz_ok: false])
    assert k.plans == [:raw]
    assert k.sql =~ "intDiv(toUnixTimestamp(ts) + 1800, 3600) AS o"

    # a segment with bots or filters, or a unique math, reads raw events
    bots = ast(%{}, %{"segments" => [%{"key" => "b", "bots" => "include"}]})
    assert compile!("time_heatmap", bots, opts).plans == [:raw]
    uu = ast(%{"series" => [%{"event" => "view", "math" => "unique_users"}]})
    assert compile!("time_heatmap", uu, opts).plans == [:raw]
  end

  test "trends accept $any" do
    a = %{
      "kind" => "trends",
      "date_range" => %{"from" => "-7d"},
      "series" => [%{"event" => "$any"}]
    }

    {:ok, [c]} = Golden.check!("time_heatmap", {a, @opts}, fn -> Query.compile(a, @opts) end)
    refute c.sql =~ "event ="
  end

  test "the zone: viewer from date_range.timezone, project by default, or a fixed name" do
    base = ast(%{})
    opts = @opts ++ [timezone: "Asia/Tokyo"]
    {:ok, _, prep, _} = Query.prepare(base, opts)
    assert {prep.timezone, prep.timezone_source} == {"Europe/Rome", "viewer"}

    {:ok, _, prep, _} = Query.prepare(put_in(base, ["time_heatmap", "timezone"], "project"), opts)
    assert {prep.timezone, prep.timezone_source} == {"Asia/Tokyo", "project"}

    {:ok, _, prep, _} =
      Query.prepare(put_in(base, ["time_heatmap", "timezone"], "America/New_York"), opts)

    assert {prep.timezone, prep.timezone_source} == {"America/New_York", "zone"}

    no_zone = put_in(base, ["date_range", "timezone"], nil)
    {:ok, _, prep, _} = Query.prepare(no_zone, opts)
    assert {prep.timezone, prep.timezone_source} == {"Asia/Tokyo", "project"}
  end

  test "kind-only limits" do
    assert error(ast(%{"series" => [%{"event" => "a"}, %{"event" => "b"}]})).message =~
             "exactly one series"

    for m <- ~w(dau wau mau per_user_avg first_time) do
      assert error(ast(%{"series" => [%{"event" => "a", "math" => m}]})).message =~ "takes math"
    end

    assert error(ast(%{"breakdown" => %{"scope" => "event", "prop" => "$os"}})).message =~
             "segments"

    assert error(ast(%{"compare" => "previous_period"})).message =~ "compare"

    assert error(ast(%{"date_range" => %{"from" => "-120d"}}, %{"axes" => "date_hour"})).message =~
             "92 days"

    assert error(ast(%{"date_range" => %{"from" => "-1100d"}}, %{"axes" => "calendar"})).message =~
             "1096 days"

    seg = fn k -> %{"key" => k} end

    assert error(ast(%{}, %{"segments" => Enum.map(~w(a b c d e f g), seg)})).code ==
             :invalid_input

    assert error(ast(%{}, %{"segments" => [seg.("a"), seg.("a")]})).message =~ "unique"
    assert error(ast(%{}, %{"axes" => "minute_hour"})).code == :invalid_input
  end

  test "event names and segment filter values are bound params" do
    evil = "x'); DROP TABLE events; --"
    f = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => evil}]

    a =
      ast(%{"series" => [%{"event" => evil, "filters" => f}]}, %{
        "segments" => [%{"key" => "s", "filters" => f}]
      })

    c = compile!("time_heatmap", a)
    refute c.sql =~ "DROP"
    assert evil in Map.values(c.params)
  end

  describe "the range in Elixir" do
    defp prep(from, to, tz, now \\ @now),
      do: %{range: {from, to}, timezone: tz, now: now}

    test "bounds resolve relative, date and instant sides in the zone, capped at now" do
      assert TimeHeatmap.bounds(prep({:rel, 7, "day"}, :now, "Europe/Rome")) ==
               {~U[2026-04-02 22:00:00Z], ~U[2026-04-10 12:00:00.001Z]}

      assert TimeHeatmap.bounds(
               prep({:date, ~D[2026-03-28]}, {:date, ~D[2026-03-29]}, "Europe/Rome")
             ) ==
               {~U[2026-03-27 23:00:00Z], ~U[2026-03-29 22:00:00Z]}

      assert TimeHeatmap.bounds(prep({:rel, 1, "week"}, {:rel, 1, "week"}, "UTC")) ==
               {~U[2026-03-30 00:00:00Z], ~U[2026-04-06 00:00:00Z]}

      assert TimeHeatmap.bounds(prep({:rel, 3, "hour"}, :now, "Asia/Kolkata")) ==
               {~U[2026-04-10 09:00:00Z], ~U[2026-04-10 12:00:00.001Z]}
    end

    test "occurrences: a spring-forward hour has none, a fall-back hour two, rows and columns count days" do
      {f, t} =
        TimeHeatmap.bounds(prep({:date, ~D[2026-03-29]}, {:date, ~D[2026-03-29]}, "Europe/Rome"))

      o = TimeHeatmap.occurrences("date_hour", f, t, "Europe/Rome")
      assert map_size(o.cells) == 23 and o.days == 1
      refute Map.has_key?(o.cells, {~D[2026-03-29], 2})
      assert o.row_keys == [~D[2026-03-29]] and o.cols[2] == nil and o.cols[3] == 1

      {f, t} =
        TimeHeatmap.bounds(
          prep(
            {:date, ~D[2026-10-25]},
            {:date, ~D[2026-10-25]},
            "Europe/Rome",
            ~U[2026-12-01 00:00:00Z]
          )
        )

      o = TimeHeatmap.occurrences("weekday_hour", f, t, "Europe/Rome")
      assert o.cells[{7, 2}] == 2 and o.rows[7] == 1 and o.cols[2] == 1

      # March 2026 starts on a Sunday: five Sundays and Mondays, four Wednesdays
      {f, t} = TimeHeatmap.bounds(prep({:date, ~D[2026-03-01]}, {:date, ~D[2026-03-31]}, "UTC"))
      o = TimeHeatmap.occurrences("weekday_hour", f, t, "UTC")
      assert o.cells[{1, 16}] == 5 and o.cells[{7, 16}] == 5 and o.cells[{3, 16}] == 4
      assert o.days == 31 and o.cols[16] == 31

      cal = TimeHeatmap.occurrences("calendar", f, t, "UTC")
      assert hd(cal.col_keys) == ~D[2026-02-23] and List.last(cal.col_keys) == ~D[2026-03-30]
      assert cal.cells[{7, ~D[2026-02-23]}] == 1 and cal.cols[~D[2026-02-23]] == 1
    end

    test "keys decode to dates" do
      assert TimeHeatmap.decode_key(20_514, "date_hour", :row) == ~D[2026-03-02]
      # (20514 + 3) div 7: the ISO week of Monday 2026-03-02
      assert TimeHeatmap.decode_key(div(20_514 + 3, 7), "calendar", :col) == ~D[2026-03-02]
      assert TimeHeatmap.decode_key(nil, "calendar", :col) == nil
      assert TimeHeatmap.decode_key("7", "weekday_hour", :row) == 7
    end
  end
end
