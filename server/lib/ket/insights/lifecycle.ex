defmodule Ket.Insights.Lifecycle do
  @moduledoc """
  Shapes lifecycle rows (`Ket.Query.Lifecycle`) into the response:

      %{kind: "lifecycle", interval: "day", timezone: "Europe/Rome",
        series: [%{series: 0, label: "...", event: "...",
                   data: [%{bucket: "2026-03-29T00:00:00+01:00", ts: 1774738800, new: 2, returning: 1,
                            resurrecting: 0, dormant: -1, incomplete: false}]}],
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil, cached: false}}

  `dormant` is negative (02 §10.3: drawn below the axis). `incomplete` marks the window holding `now`: it is
  still running, so its counts can still change.
  """

  def shape(ast, prep, [{cur, res}]) do
    [spec] = ast.series

    data =
      for [ts, bucket, n, ret, rs, dor, running] <- res.rows do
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

    %{
      kind: "lifecycle",
      interval: prep.interval,
      timezone: prep.timezone,
      series: [%{series: 0, label: spec.label || spec.event, event: spec.event, data: data}],
      meta: Map.merge(res.meta, %{plans: cur.plans, rollup: nil, sampled: nil, cached: false})
    }
  end
end
