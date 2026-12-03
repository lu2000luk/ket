defmodule Ket.Insights.TimeHeatmapSummaryTest do
  # The summary facts of 15 §3.6 on fixtures, and the heatmap shape of SQL insights (15 §3.8). Pure.
  use ExUnit.Case, async: true

  alias Ket.Insights.TimeHeatmap

  @weekend [6, 7]

  defp summary(axes, cells),
    do: TimeHeatmap.summary(axes, cells, cells |> Enum.map(&elem(&1, 2)) |> Enum.sum(), @weekend)

  test "sparse: under 20 events or fewer than 5 cells" do
    assert summary("weekday_hour", [{1, 9, 3}, {2, 9, 4}]) == %{kind: "sparse"}

    assert summary("weekday_hour", [{1, 9, 30}, {2, 9, 4}, {3, 9, 4}, {4, 9, 4}]) == %{
             kind: "sparse"
           }

    assert TimeHeatmap.summary("weekday_hour", for(h <- 0..5, do: {1, h, 3}), 19, @weekend) == %{
             kind: "sparse"
           }
  end

  test "flat: the largest cell at most 1.5 x the mean" do
    cells = for d <- 1..7, h <- 0..23, do: {d, h, if(h == 12, do: 3, else: 2)}
    assert summary("weekday_hour", cells) == %{kind: "flat"}
  end

  test "weekday_band: weekdays hold >= 85 % and their peaks fall in 9..12" do
    peaks = [{1, 9}, {2, 10}, {3, 11}, {4, 12}, {5, 9}]

    cells =
      for(d <- 1..5, h <- 0..23, do: {d, h, if({d, h} in peaks, do: 20, else: 1)}) ++ [{6, 12, 2}]

    assert %{kind: "weekday_band", band: [9, 12], share: share} = summary("weekday_hour", cells)
    assert share > 0.85
  end

  test "weekend: the weekend holds >= 60 %, around its busiest hour" do
    cells = [{6, 11, 20}, {7, 11, 15}, {6, 10, 5}, {1, 9, 2}, {2, 9, 2}, {3, 9, 1}]
    assert summary("weekday_hour", cells) == %{kind: "weekend", col: 11, value: 35, share: 0.8889}
  end

  test "peak: the busiest cell and the hours around it at >= 70 % of it" do
    cells = [{1, 16, 40}, {1, 17, 30}, {2, 9, 5}, {3, 20, 5}, {6, 12, 10}, {7, 3, 10}]

    assert summary("weekday_hour", cells) ==
             %{kind: "peak", row: 1, col: 16, value: 40, share: 0.4, band: [16, 17]}

    # a band of 4 hours, the larger neighbour first: "between 14 and 17"
    wide = [{1, 14, 30}, {1, 15, 35}, {1, 16, 40}, {1, 17, 29}, {2, 3, 5}, {6, 1, 5}]
    assert %{kind: "peak", band: [14, 17]} = summary("weekday_hour", wide)

    # bands wrap midnight; day-of-month grids only get the peak rule
    late = [{3, 23, 40}, {3, 0, 35}, {4, 9, 2}, {5, 9, 2}, {6, 9, 2}]
    assert %{kind: "peak", row: 3, col: 23, band: [23, 0]} = summary("monthday_hour", late)
  end

  test "peak_day: calendar and date x hour" do
    mon = ~D[2026-11-02]
    cal = [{2, mon, 50}, {1, mon, 5}, {3, mon, 5}, {4, mon, 5}, {5, mon, 5}]

    assert summary("calendar", cal) == %{
             kind: "peak_day",
             date: "2026-11-03",
             value: 50,
             share: 0.7143
           }

    dh = [
      {~D[2026-11-03], 16, 30},
      {~D[2026-11-03], 15, 10},
      {~D[2026-11-02], 9, 5},
      {~D[2026-11-04], 9, 5},
      {~D[2026-11-05], 9, 5}
    ]

    assert summary("date_hour", dh) == %{
             kind: "peak_day",
             date: "2026-11-03",
             col: 16,
             value: 40,
             share: 0.7273
           }
  end

  test "SQL insights: cells, summed totals and the summary from the result's columns" do
    res = %{
      columns: [%{name: "dow"}, %{name: "hour"}, %{name: "n"}, %{name: "kind"}],
      rows:
        [
          [1, 16, "40", "all"],
          [1, 16, 2, "all"],
          [1, 17, 30, "all"],
          ["2", 9, 5, "all"],
          [3, 20, 5, "all"]
        ] ++
          [[6, 12, 10, "all"], [7, 3, 10, "all"], [1, 16, 1, "errors"]]
    }

    viz = %{
      "type" => "time_heatmap",
      "row" => "dow",
      "col" => "hour",
      "value" => "n",
      "segment" => "kind"
    }

    h = TimeHeatmap.from_sql(res, viz)

    assert h.axes == "weekday_hour" and h.rows == Enum.to_list(1..7) and
             h.cols == Enum.to_list(0..23)

    assert [all, errors] = h.segments
    assert all.key == "all" and hd(all.cells) == [1, 16, 42] and all.total == 102
    assert all.row_totals == [[1, 72], [2, 5], [3, 5], [6, 10], [7, 10]]
    assert %{kind: "peak", row: 1, col: 16} = all.summary
    assert errors.cells == [[1, 16, 1]] and errors.summary == %{kind: "sparse"}

    assert %{error: _} = TimeHeatmap.from_sql(res, Map.put(viz, "value", "missing"))
  end

  test "from_sql: at most 6 segments, non-number values left out, text hours get no summary" do
    cols = Enum.map(~w(dow hour n kind), &%{name: &1})
    rows = for i <- 1..8, do: [1, 16, 1, "s#{i}"]
    viz = %{"row" => "dow", "col" => "hour", "value" => "n", "segment" => "kind"}

    h = TimeHeatmap.from_sql(%{columns: cols, rows: rows ++ [[1, 17, [1, 2], "s1"]]}, viz)
    assert Enum.map(h.segments, & &1.key) == ~w(s1 s2 s3 s4 s5 s6)
    assert hd(h.segments).cells == [[1, 16, 1]]

    text = for d <- 1..7, h <- 9..12, do: [d, "#{h}:00", 10]

    t =
      TimeHeatmap.from_sql(%{columns: Enum.take(cols, 3), rows: text}, Map.delete(viz, "segment"))

    assert [%{summary: nil, total: 280}] = t.segments
  end
end
