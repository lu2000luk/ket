defmodule Ket.Insights.Trends do
  @moduledoc """
  Trends display options (`trends: %{display, smoothing}`), applied to the shaped series, formula results and
  compare series after the query, in this order:

    * `display: "cumulative"`: each point is the running total of the points up to it (a missing value adds
      0). For `unique_users`/`dau` the compiler already counts each actor once, in its first bucket, so the
      running total is the distinct actors so far;
    * `smoothing: k` (k > 1): each point is the mean of the last `k` points that have a value (fewer at the
      start of the range, like PostHog's smoothing intervals); nil when none has.

  `total` stays the sum of the raw buckets.
  """

  def display(shaped, %{kind: "trends", trends: %{display: d, smoothing: k}}) do
    f = &transform(&1, d, k)

    shaped
    |> Map.update!(:series, fn ss -> Enum.map(ss, f) end)
    |> Map.update!(:formula, fn fs -> fs && Enum.map(fs, f) end)
    |> Map.update!(:compare, fn ss -> ss && Enum.map(ss, f) end)
  end

  def display(shaped, _ast), do: shaped

  defp transform(series, d, k) do
    values = series.data |> Enum.map(& &1.value) |> cumulative(d) |> smooth(k)
    %{series | data: Enum.zip_with(series.data, values, &%{&1 | value: &2})}
  end

  defp cumulative(values, "cumulative"),
    do: values |> Enum.scan(0, &((&1 || 0) + &2))

  defp cumulative(values, _), do: values

  defp smooth(values, k) when k <= 1, do: values

  defp smooth(values, k) do
    values
    |> Enum.with_index()
    |> Enum.map(fn {_, i} ->
      case values |> Enum.slice(max(i - k + 1, 0)..i//1) |> Enum.reject(&is_nil/1) do
        [] -> nil
        xs -> Enum.sum(xs) / length(xs)
      end
    end)
  end
end
