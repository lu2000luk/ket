defmodule Ket.Insights.Correlation do
  @moduledoc """
  Shapes funnel correlation rows (`Ket.Query.Correlation`) into the response:

      %{kind: "funnel_correlation", correlation_type: "events" | "properties", order: "ordered",
        window: %{value: 14, unit: "day"}, timezone: "UTC", converted: 40, dropped: 60,
        results: [%{event: "x"} | %{scope: "user", prop: "plan", value: "pro"}
                  + %{converted: 30, dropped: 5, odds_ratio: 9.1, p_value: 0.0001,
                      correlation: "success" | "failure" | "neutral"}],
        meta: %{query_ms, rows_read, bytes_read, plans: [:raw], rollup: nil, sampled: nil, cached: false}}

  `converted`/`dropped` at the top are all users who entered the funnel and did or did not reach its last step;
  per result, those of them that have the feature.
  """
  alias Ket.Query.Result

  def shape(ast, prep, [{_cur, %Result{rows: rows} = res}]) do
    {value, unit} = ast.funnel.window
    c = ast.correlation

    {totals, features} =
      case rows do
        [["", "", s, f | _] | rest] -> {{s, f}, rest}
        [] -> {{0, 0}, []}
      end

    %{
      kind: ast.kind,
      correlation_type: c.type,
      order: ast.funnel.order,
      window: %{value: value, unit: unit},
      timezone: prep.timezone,
      converted: elem(totals, 0),
      dropped: elem(totals, 1),
      results: Enum.map(features, &result(c, &1)),
      meta: Map.merge(res.meta, %{plans: [:raw], rollup: nil, sampled: nil, cached: false})
    }
  end

  defp result(c, [k1, k2, s, f, _, _, odds, p]) do
    feature(c, k1, k2)
    |> Map.merge(%{
      converted: s,
      dropped: f,
      odds_ratio: odds,
      p_value: p,
      correlation: dir(odds)
    })
  end

  defp feature(%{type: "events"}, k1, _), do: %{event: k1}

  defp feature(%{props: props}, k1, k2) do
    p = Enum.at(props, String.to_integer(k1))
    %{scope: p.scope, prop: p.prop, value: k2}
  end

  defp dir(odds) when odds > 1, do: "success"
  defp dir(odds) when odds < 1, do: "failure"
  defp dir(_), do: "neutral"
end
