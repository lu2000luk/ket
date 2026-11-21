defmodule Ket.Insights.Correlation do
  @moduledoc """
  Shapes funnel correlation rows (`Ket.Query.Correlation`) into the response:

      %{kind: "funnel_correlation", correlation_type: "events" | "properties" | "user_properties",
        order: "ordered", window: %{value: 14, unit: "day"}, target_step: 2, timezone: "UTC",
        converted: 40, dropped: 60,
        results: [%{event: "x"} | %{scope: "user", prop: "plan", value: "pro"}
                  + %{converted: 30, dropped: 5, odds_ratio: 9.1, p_value: 0.0001,
                      correlation: "success" | "failure" | "neutral", breakdown: nil | "value"}],
        breakdowns: nil | [%{breakdown: "value", converted: 10, dropped: 20}],
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil | 0.1, cached: false}}

  `converted`/`dropped` at the top are all users who entered the funnel and did or did not reach the target
  step (summed over breakdown values); per result, those of them that have the feature. With `sampling` the
  counts are scaled back up; odds and p-values are those of the sample.
  """

  def shape(ast, prep, [{_cur, res}]) do
    {value, unit} = ast.funnel.window
    c = ast.correlation
    groups = res.rows |> Enum.chunk_by(&hd/1)

    per_bd =
      for [[bd, "", "", s, f | _] | features] <- groups do
        {bd, scale(s, ast.sampling), scale(f, ast.sampling),
         Enum.map(features, &result(c, &1, ast))}
      end

    %{
      kind: ast.kind,
      correlation_type: c.type,
      order: ast.funnel.order,
      window: %{value: value, unit: unit},
      target_step: c.target_step,
      timezone: prep.timezone,
      converted: per_bd |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      dropped: per_bd |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
      results: Enum.flat_map(per_bd, &elem(&1, 3)),
      breakdowns:
        if(ast.breakdown,
          do: for({bd, s, f, _} <- per_bd, do: %{breakdown: bd, converted: s, dropped: f})
        ),
      meta:
        Map.merge(res.meta, %{plans: [:raw], rollup: nil, sampled: ast.sampling, cached: false})
    }
  end

  defp result(c, [bd, k1, k2, s, f, _, _, odds, p], ast) do
    feature(c, k1, k2)
    |> Map.merge(%{
      converted: scale(s, ast.sampling),
      dropped: scale(f, ast.sampling),
      odds_ratio: odds,
      p_value: p,
      correlation: dir(odds),
      breakdown: if(ast.breakdown, do: bd)
    })
  end

  defp feature(%{type: "events"}, k1, _), do: %{event: k1}
  defp feature(%{type: "user_properties"}, k1, k2), do: %{scope: "user", prop: k1, value: k2}

  defp feature(%{props: props}, k1, k2) do
    p = Enum.at(props, String.to_integer(k1))
    %{scope: p.scope, prop: p.prop, value: k2}
  end

  defp scale(n, nil), do: n
  defp scale(n, f), do: round(n / f)

  defp dir(odds) when odds > 1, do: "success"
  defp dir(odds) when odds < 1, do: "failure"
  defp dir(_), do: "neutral"
end
