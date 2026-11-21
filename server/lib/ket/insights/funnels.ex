defmodule Ket.Insights.Funnels do
  @moduledoc """
  Shapes funnel rows (`Ket.Query.Funnels`) into the response:

      %{kind: "funnel", order: "ordered", window: %{value: 14, unit: "day"}, timezone: "Europe/Rome",
        results: [%{breakdown: nil | "value",
                    steps: [%{step: 0, event: "...", label: "...", count: 10, conversion_rate: 1.0,
                              step_conversion_rate: 1.0, drop_off: 0,
                              avg_time_to_convert: nil | seconds, median_time_to_convert: nil | seconds}]}],
        compare: nil | results,          # the previous period, same shape
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled, cached: false}}

  `conversion_rate` is relative to the first step, `step_conversion_rate` to the previous one (nil when that
  is 0); `drop_off` is the users lost since the previous step. Times are from the previous step.
  """
  alias Ket.Query.Result

  def shape(ast, prep, [{_cur, res} | rest]) do
    {value, unit} = ast.funnel.window

    %{
      kind: ast.kind,
      order: ast.funnel.order,
      window: %{value: value, unit: unit},
      timezone: prep.timezone,
      results: results(ast, res),
      compare: compare(ast, rest),
      meta:
        Map.merge(
          %{cached: false},
          Map.merge(res.meta, %{plans: [:raw], rollup: nil, sampled: ast.sampling})
        )
    }
  end

  defp compare(ast, [{_, prev}]), do: results(ast, prev)
  defp compare(_, []), do: nil

  defp results(ast, %Result{rows: []}) when ast.breakdown == nil do
    n = length(ast.series)
    none = List.duplicate(nil, n - 1)
    [result(ast, ["", List.duplicate(0, n), none, none])]
  end

  defp results(ast, %Result{rows: rows}), do: Enum.map(rows, &result(ast, &1))

  defp result(ast, [bd, counts, avg_t, med_t]) do
    counts = Enum.map(counts, &scale(&1, ast.sampling))
    first = hd(counts)

    steps =
      [ast.series, counts, [nil | counts], [nil | avg_t], [nil | med_t]]
      |> Enum.zip()
      |> Enum.with_index()
      |> Enum.map(fn {{s, c, prev, avg, med}, i} ->
        %{
          step: i,
          event: s.event,
          label: s.label || s.event,
          count: c,
          conversion_rate: rate(c, first),
          step_conversion_rate: rate(c, prev || c),
          drop_off: if(prev, do: prev - c, else: 0),
          avg_time_to_convert: avg,
          median_time_to_convert: med
        }
      end)

    %{breakdown: if(ast.breakdown, do: bd), steps: steps}
  end

  defp scale(c, nil), do: c
  defp scale(c, f), do: round(c / f)

  defp rate(_, 0), do: nil
  defp rate(c, base), do: c / base
end
