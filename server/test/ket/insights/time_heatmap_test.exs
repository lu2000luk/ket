defmodule Ket.Insights.TimeHeatmapTest do
  # The time heatmap kind (15 §3) on every analytics backend of the shared suite, with hand-computed results:
  # distinct-count totals, segments in one scan, `average` per occurrence, DST days (Europe/Rome,
  # America/New_York), +05:30 and +05:45 zones on raw events, the rollup path, and the result parity.
  use Ket.AnalyticsCase

  alias Ket.Insights
  alias Ket.Ops.Insights.Query.Input
  alias Ket.QueryFixture, as: F

  @now ~U[2026-12-01 12:00:00Z]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)

    F.events(fx, [
      # UTC, 2026-03-02 (Mon) .. 2026-03-15 (Sun): two Mondays
      {"h1", 1, "hm", "2026-03-02 16:10:00", session: 1},
      {"h2", 1, "hm", "2026-03-02 16:40:00", session: 1},
      {"h3", 1, "hm", "2026-03-02 17:05:00", session: 1},
      {"h4", 2, "hm", "2026-03-09 16:20:00", session: 2},
      {"h5", 2, "hm", "2026-03-03 09:00:00", session: 2},
      {"h6", 3, "hm", "2026-03-07 11:00:00", bot: 1},
      {"h7", 1, "other", "2026-03-08 23:30:00", []},
      # Europe/Rome: 2026-03-29 skips 02:00, 2026-10-25 has 02:00 twice
      {"r1", 4, "dst", "2026-03-29 00:30:00", []},
      {"r2", 4, "dst", "2026-03-29 01:30:00", []},
      {"r3", 4, "dst", "2026-10-25 00:30:00", []},
      {"r4", 5, "dst", "2026-10-25 01:30:00", []},
      # America/New_York: 2026-03-08 skips 02:00
      {"n1", 6, "ny", "2026-03-08 06:30:00", []},
      {"n2", 6, "ny", "2026-03-08 07:30:00", []},
      # Asia/Kolkata (+05:30): 15:40, 16:15, 16:45; Asia/Kathmandu (+05:45): 15:55, 16:30, 17:00
      {"k1", 7, "ist", "2026-03-02 10:45:00", []},
      {"k2", 7, "ist", "2026-03-02 11:15:00", []},
      {"k3", 8, "ist", "2026-03-02 10:10:00", []}
    ])

    fx
  end

  defp run(fx, ast, opts) do
    ast
    |> Insights.run(
      [env_id: F.env(), database: fx.db, canon_fn: fx.canon, conn: fx.r, now: @now, prefer: :raw] ++
        opts
    )
    |> parity({ast, opts})
  end

  defp run!(fx, ast, opts \\ []) do
    {:ok, r} = run(fx, ast, opts)
    r
  end

  defp hm(event, from, to, tz, opts \\ %{}, series \\ %{}) do
    %{
      "kind" => "time_heatmap",
      "date_range" => %{"from" => from, "to" => to},
      "series" => [Map.merge(%{"event" => event}, series)],
      "time_heatmap" => Map.merge(%{"timezone" => tz}, opts)
    }
  end

  defp week(opts \\ %{}, series \\ %{}),
    do: hm("hm", "2026-03-02", "2026-03-15", "UTC", opts, series)

  defp seg(r, i \\ 0), do: Enum.at(r.segments, i)

  test "weekday x hour: counts, and the totals of uniques are distinct counts", fx do
    r = run!(fx, week())
    assert r.kind == "time_heatmap" and r.axes == "weekday_hour" and r.timezone == "UTC"
    assert r.rows == Enum.to_list(1..7) and r.cols == Enum.to_list(0..23)

    assert r.meta.timezone == "UTC" and r.meta.timezone_source == "zone" and
             r.meta.plans == [:raw]

    s = seg(r)
    assert s.cells == [[1, 16, 3], [1, 17, 1], [2, 9, 1]]
    assert s.row_totals == [[1, 4], [2, 1]]
    assert s.col_totals == [[9, 1], [16, 3], [17, 1]]
    assert s.total == 5
    assert s.summary == %{kind: "sparse"}

    u = run!(fx, week(%{}, %{"math" => "unique_users"})) |> seg()
    assert u.cells == [[1, 16, 2], [1, 17, 1], [2, 9, 1]]
    # Monday: users 1 and 2, not 2 + 1 + ... per cell
    assert u.row_totals == [[1, 2], [2, 1]]
    assert u.col_totals == [[9, 1], [16, 2], [17, 1]]
    assert u.total == 2

    ss = run!(fx, week(%{}, %{"math" => "unique_sessions"})) |> seg()
    assert ss.row_totals == [[1, 2], [2, 1]] and ss.total == 2
  end

  test "segments are one scan: All traffic | Bots; $any counts every event", fx do
    segs = [
      %{"key" => "all", "label" => "All traffic"},
      %{"key" => "bots", "label" => "Bots", "bots" => "only"}
    ]

    r = run!(fx, week(%{"segments" => segs}))
    assert [all, bots] = r.segments
    assert all.key == "all" and all.label == "All traffic" and all.total == 5
    assert all.cells == [[1, 16, 3], [1, 17, 1], [2, 9, 1]]
    assert bots.cells == [[6, 11, 1]] and bots.total == 1 and bots.row_totals == [[6, 1]]

    any = run!(fx, hm("$any", "2026-03-02", "2026-03-15", "UTC")) |> seg()
    # hm (5), other (1), ny (2), ist (3)
    assert [7, 23, 1] in any.cells and [1, 10, 2] in any.cells and any.total == 11

    no_marginals = run!(fx, week(%{"marginals" => false, "summary" => false})) |> seg()
    assert no_marginals.row_totals == nil and no_marginals.summary == nil
  end

  test "average: per occurrence of the cell, totals per day, empty hours count", fx do
    s = run!(fx, week(%{"aggregate" => "average"})) |> seg()
    # two Mondays and Tuesdays in the 14 days
    assert s.cells == [[1, 16, 1.5], [1, 17, 0.5], [2, 9, 0.5]]
    assert s.row_totals == [[1, 2.0], [2, 0.5]]
    assert s.col_totals == [[9, 1 / 14], [16, 3 / 14], [17, 1 / 14]]
    assert s.total == 5 / 14

    # per Monday 16:00 one user each, not the two distinct users of both Mondays
    u = run!(fx, week(%{"aggregate" => "average"}, %{"math" => "unique_users"})) |> seg()
    assert [1, 16, 1.0] in u.cells

    # totals are distinct users per day: one on each Monday (not 16:00 + 17:00 on 03-02), three user-days in 14
    assert u.row_totals == [[1, 1.0], [2, 0.5]]
    assert u.col_totals == [[9, 1 / 14], [16, 2 / 14], [17, 1 / 14]]
    assert u.total == 3 / 14
  end

  test "DST in Europe/Rome: no 02:00 on 2026-03-29, two on 2026-10-25", fx do
    spring =
      run!(fx, hm("dst", "2026-03-29", "2026-03-29", "Europe/Rome", %{"axes" => "date_hour"}))

    assert spring.rows == ["2026-03-29"] and spring.meta.timezone == "Europe/Rome"
    assert seg(spring).cells == [["2026-03-29", 1, 1], ["2026-03-29", 3, 1]]

    fall = hm("dst", "2026-10-25", "2026-10-25", "Europe/Rome", %{"axes" => "date_hour"})
    assert seg(run!(fx, fall)).cells == [["2026-10-25", 2, 2]]

    avg = put_in(fall, ["time_heatmap", "aggregate"], "average")
    assert seg(run!(fx, avg)).cells == [["2026-10-25", 2, 1.0]]

    uu = put_in(fall, ["series"], [%{"event" => "dst", "math" => "unique_users"}])
    assert seg(run!(fx, uu)).cells == [["2026-10-25", 2, 2]]
  end

  test "DST in America/New_York, as weekday x hour", fx do
    r = run!(fx, hm("ny", "2026-03-08", "2026-03-08", "America/New_York"))
    assert seg(r).cells == [[7, 1, 1], [7, 3, 1]]
  end

  test "+05:30 and +05:45 zones read raw events and keep local hours", fx do
    k = hm("ist", "2026-03-02", "2026-03-08", "Asia/Kolkata")
    r = run!(fx, k, prefer: nil)
    assert r.meta.plans == [:raw]
    assert seg(r).cells == [[1, 15, 1], [1, 16, 2]]

    # 16:15 and 16:45 are one occurrence of Monday 16:00 (a UTC hour key would make it two)
    avg =
      k
      |> put_in(["time_heatmap", "aggregate"], "average")
      |> put_in(["series"], [%{"event" => "ist", "math" => "unique_users"}])

    assert seg(run!(fx, avg)).cells == [[1, 15, 1.0], [1, 16, 1.0]]

    n = run!(fx, hm("ist", "2026-03-02", "2026-03-08", "Asia/Kathmandu"))
    assert seg(n).cells == [[1, 15, 1], [1, 16, 1], [1, 17, 1]]
  end

  test "the rollup answers totals in whole-hour zones like raw events", fx do
    for agg <- ~w(sum average), tz <- ["UTC", "Europe/Rome"] do
      q = hm("hm", "2026-03-02", "2026-03-15", tz, %{"aggregate" => agg})
      rollup = run!(fx, q, prefer: nil)
      raw = run!(fx, q)
      assert rollup.meta.plans == [:rollup] and rollup.meta.rollup == "event_hourly"
      assert raw.meta.plans == [:raw]
      assert rollup.segments == raw.segments
    end
  end

  test "calendar and day of month", fx do
    cal = run!(fx, hm("hm", "2026-03-01", "2026-03-31", "UTC", %{"axes" => "calendar"}))
    assert cal.rows == Enum.to_list(1..7)
    assert hd(cal.cols) == "2026-02-23" and List.last(cal.cols) == "2026-03-30"
    s = seg(cal)
    assert s.cells == [[1, "2026-03-02", 3], [1, "2026-03-09", 1], [2, "2026-03-02", 1]]
    assert s.col_totals == [["2026-03-02", 4], ["2026-03-09", 1]]

    md = run!(fx, hm("hm", "2026-03-01", "2026-03-31", "UTC", %{"axes" => "monthday_hour"}))
    assert md.rows == Enum.to_list(1..31)
    assert seg(md).cells == [[2, 16, 2], [2, 17, 1], [3, 9, 1], [9, 16, 1]]
  end

  test "the viewer's zone, the project's by default", fx do
    q = put_in(week(), ["date_range", "timezone"], "Europe/Rome")
    viewer = run!(fx, put_in(q, ["time_heatmap", "timezone"], "viewer"), timezone: "Asia/Tokyo")
    assert viewer.timezone == "Europe/Rome" and viewer.meta.timezone_source == "viewer"
    assert viewer.meta.project_timezone == "Asia/Tokyo"

    project = run!(fx, put_in(q, ["time_heatmap", "timezone"], "project"), timezone: "Asia/Tokyo")
    assert project.timezone == "Asia/Tokyo" and project.meta.timezone_source == "project"
  end

  test "trends accept $any", fx do
    q = %{
      "kind" => "trends",
      "interval" => "day",
      "date_range" => %{"from" => "2026-03-02", "to" => "2026-03-08", "timezone" => "UTC"},
      "series" => [%{"event" => "$any"}]
    }

    r = run!(fx, q)
    # hm (4, bots excluded), other (1), ny (2), ist (3)
    assert hd(r.series).total == 10
    assert run!(fx, q, prefer: nil).series == r.series
  end

  test "insights.query accepts the kind" do
    input = Map.put(week(%{"segments" => [%{"key" => "all"}]}), "env_id", "env_x")
    assert {:ok, _} = OpenApiSpex.cast_value(input, Input.schema())
  end
end
