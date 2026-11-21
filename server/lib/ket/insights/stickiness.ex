defmodule Ket.Insights.Stickiness do
  @moduledoc """
  Shapes stickiness rows (`Ket.Query.Stickiness`) into the response:

      %{kind: "stickiness", interval: "day", timezone: "Europe/Rome", intervals: 7,
        series: [%{series: 0, label: "...", event: "...", total: 12,
                   data: [%{intervals: 1, users: 5}, ..., %{intervals: 7, users: 1}]}],
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil, cached: false}}

  `data` has one entry per count 1..`intervals` (the windows the range touches): the users active in exactly
  that many windows. `total` is the users active at least once.
  """

  def shape(ast, prep, [{cur, res}]) do
    series =
      for [s, n, ks, vs] <- res.rows do
        spec = Enum.at(ast.series, s)
        h = Map.new(Enum.zip(ks, vs))

        %{
          series: s,
          label: spec.label || spec.event,
          event: spec.event,
          total: Enum.sum(vs),
          data: for(k <- 1..n//1, do: %{intervals: k, users: Map.get(h, k, 0)})
        }
      end

    %{
      kind: "stickiness",
      interval: prep.interval,
      timezone: prep.timezone,
      intervals: res.rows |> hd() |> Enum.at(1),
      series: series,
      meta: Map.merge(res.meta, %{plans: cur.plans, rollup: nil, sampled: nil, cached: false})
    }
  end
end
