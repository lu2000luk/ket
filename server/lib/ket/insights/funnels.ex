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

  `viz: "time_to_convert"` returns, instead of `results`, `time_to_convert: %{from_step, to_step, users,
  average, median, bins: [%{from, to, users}]}` (seconds; `from` inclusive, `to` exclusive; every bin
  between the first and the last is listed). `viz: "trends"` returns `trends: [%{breakdown, from_step,
  to_step, data: [%{bucket, ts, entered, converted, conversion_rate}]}]`.
  """
  alias Ket.Query.Result

  def shape(%{funnel: %{viz: "time_to_convert"}} = ast, prep, [{_cur, res} | rest]) do
    f = ast.funnel

    ast
    |> base(prep, res)
    |> Map.merge(%{
      time_to_convert: ttc(f, res.rows, ast.sampling),
      compare: Enum.map(rest, fn {_, prev} -> ttc(f, prev.rows, ast.sampling) end) |> List.first()
    })
  end

  def shape(%{funnel: %{viz: "trends"}} = ast, prep, [{_cur, res} | rest]) do
    ast
    |> base(prep, res)
    |> Map.merge(%{
      trends: trends(ast, res.rows),
      compare: Enum.map(rest, fn {_, prev} -> trends(ast, prev.rows) end) |> List.first()
    })
  end

  def shape(ast, prep, [{_cur, res} | rest]) do
    ast
    |> base(prep, res)
    |> Map.merge(%{results: results(ast, res), compare: compare(ast, rest)})
  end

  defp base(ast, prep, res) do
    {value, unit} = ast.funnel.window

    %{
      kind: ast.kind,
      order: ast.funnel.order,
      viz: ast.funnel.viz,
      window: %{value: value, unit: unit},
      timezone: prep.timezone,
      meta:
        Map.merge(
          %{cached: false},
          Map.merge(res.meta, %{plans: [:raw], rollup: nil, sampled: ast.sampling})
        )
    }
  end

  defp ttc(f, rows, sampling) do
    {avg, med} =
      case rows do
        [[_, _, _, _, a, m] | _] -> {a, m}
        [] -> {nil, nil}
      end

    by_bin = Map.new(rows, fn [bin, users | _] -> {bin, scale(users, sampling)} end)

    bins =
      case rows do
        [] ->
          []

        [[_, _, low, width | _] | _] ->
          last = rows |> List.last() |> hd()

          for b <- 0..last//1 do
            from = low + b * width
            %{from: from, to: from + width, users: Map.get(by_bin, b, 0)}
          end
      end

    %{
      from_step: f.from_step,
      to_step: f.to_step,
      users: by_bin |> Map.values() |> Enum.sum(),
      average: avg,
      median: med,
      bins: bins
    }
  end

  defp trends(ast, rows) do
    f = ast.funnel
    rows = if ast.breakdown, do: Enum.reject(rows, fn [bd | _] -> bd == "" end), else: rows

    rows
    |> Enum.group_by(&hd/1)
    |> Enum.map(fn {bd, rs} ->
      data =
        for [_, ts, bucket, entered, converted] <- rs do
          entered = scale(entered, ast.sampling)
          converted = scale(converted, ast.sampling)

          %{
            bucket: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, bucket, "\\1:\\2"),
            ts: ts,
            entered: entered,
            converted: converted,
            conversion_rate: rate(converted, entered)
          }
        end

      %{
        breakdown: if(ast.breakdown, do: bd),
        from_step: f.from_step,
        to_step: f.to_step,
        data: data
      }
    end)
    |> Enum.sort_by(fn t ->
      {t.breakdown == "$other", -Enum.sum(Enum.map(t.data, & &1.entered)), t.breakdown || ""}
    end)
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
