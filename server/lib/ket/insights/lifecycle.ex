defmodule Ket.Insights.Lifecycle do
  @moduledoc """
  Shapes lifecycle rows (`Ket.Query.Lifecycle`) into the response:

      %{kind: "lifecycle", interval: "day", timezone: "Europe/Rome",
        series: [%{series: 0, label: "...", event: "...", breakdown: nil | "value",
                   data: [%{bucket: "2026-03-29T00:00:00+01:00", ts: 1774738800, new: 2, returning: 1,
                            resurrecting: 0, dormant: -1, incomplete: false}]}],
        compare: nil | [series, ...],     # the earlier range (`compare`, `compare_to`), same shape
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil, cached: false}}

  `dormant` is negative (02 §10.3: drawn below the axis). `incomplete` marks the window holding `now`: it is
  still running, so its counts can still change. With a breakdown (user scope), one entry per value, largest
  (by active users) first, `$other` last.
  """

  def shape(ast, prep, [{cur, res} | rest]) do
    %{
      kind: "lifecycle",
      interval: prep.interval,
      timezone: prep.timezone,
      series: series(ast, res),
      compare:
        case rest do
          [{_, prev}] -> series(ast, prev)
          [] -> nil
        end,
      meta: Map.merge(res.meta, %{plans: cur.plans, rollup: nil, sampled: nil, cached: false})
    }
  end

  defp series(ast, res) do
    [spec] = ast.series

    rows =
      if ast.breakdown, do: Enum.reject(res.rows, fn [bd | _] -> bd == "" end), else: res.rows

    rows
    |> Enum.group_by(&hd/1)
    |> Enum.map(fn {bd, rs} ->
      %{
        series: 0,
        label: spec.label || spec.event,
        event: spec.event,
        breakdown: if(ast.breakdown, do: bd),
        data: Enum.map(rs, &point/1)
      }
    end)
    |> Enum.sort_by(fn s ->
      active = s.data |> Enum.map(&(&1.new + &1.returning + &1.resurrecting)) |> Enum.sum()
      {s.breakdown == "$other", -active, s.breakdown || ""}
    end)
  end

  defp point([_bd, ts, bucket, n, ret, rs, dor, running]) do
    %{
      bucket: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, bucket, "\\1:\\2"),
      ts: ts,
      new: n,
      returning: ret,
      resurrecting: rs,
      dormant: -dor,
      incomplete: running == 1
    }
  end
end
