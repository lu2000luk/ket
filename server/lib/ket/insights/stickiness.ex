defmodule Ket.Insights.Stickiness do
  @moduledoc """
  Shapes stickiness rows (`Ket.Query.Stickiness`) into the response:

      %{kind: "stickiness", interval: "day", timezone: "Europe/Rome", intervals: 7,
        series: [%{series: 0, label: "...", event: "...", breakdown: nil | "value", total: 12,
                   data: [%{intervals: 1, users: 5}, ..., %{intervals: 7, users: 1}]}],
        compare: nil | [series, ...],     # the earlier range (`compare`, `compare_to`), same shape
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil, cached: false}}

  `data` has one entry per count 1..`intervals` (the windows the range touches): the users active in exactly
  that many windows. `total` is the users active at least once. With a breakdown, one entry per series and
  value (largest first, `$other` last).
  """

  def shape(ast, prep, [{cur, res} | rest]) do
    %{
      kind: "stickiness",
      interval: prep.interval,
      timezone: prep.timezone,
      intervals: res.rows |> hd() |> Enum.at(2),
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
    rows =
      if ast.breakdown, do: Enum.reject(res.rows, fn [_, bd | _] -> bd == "" end), else: res.rows

    rows
    |> Enum.map(fn [s, bd, n, ks, vs] ->
      spec = Enum.at(ast.series, s)
      h = Map.new(Enum.zip(ks, vs))

      %{
        series: s,
        label: spec.label || spec.event,
        event: spec.event,
        breakdown: if(ast.breakdown, do: bd),
        total: Enum.sum(vs),
        data: for(k <- 1..n//1, do: %{intervals: k, users: Map.get(h, k, 0)})
      }
    end)
    |> Enum.sort_by(&{&1.series, &1.breakdown == "$other", -&1.total, &1.breakdown || ""})
  end
end
