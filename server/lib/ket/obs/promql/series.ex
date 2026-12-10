defmodule Ket.Obs.PromQL.Series do
  @moduledoc """
  `otel_metrics` rows (the `:samples` / `:series` statements of `Ket.Obs.PromQL.Compile`) as Prometheus series
  (21 §5.3.4): `%{labels, samples}` with `samples` a tuple of `{t_ms, value}` in time order.

    * labels: `__name__`, `job` (the service) and the point attributes as `Ket.Obs.PromQL.Compile.label_name/1`
      names them; `le` on histogram buckets and `quantile` on summary quantiles; empty values are no label
    * a histogram gives one series per bucket (cumulative counts up to `le`, `+Inf` the total) plus `_sum` and
      `_count`; an exponential histogram is converted to classic buckets at its stored bounds (`base^index` with
      `base = 2^(2^-scale)`, the zero bucket at `le="0"`, negative buckets below it)
    * delta temporality (monotonic sums, histograms) is summed into a cumulative series from the window's first
      point, so `rate()` and `increase()` read it like a Prometheus counter
    * with `masked` attribute keys, their values read `[masked]`
  """

  alias Ket.Obs.PromQL.{Compile, Num}

  @masked "[masked]"

  @doc """
  The series of `rows` for the selected `parts` (`%{otel_name => [{prom_name, part}]}`), keeping those whose labels
  satisfy `matchers` (compiled). `opts`: `masked` (attribute keys).
  """
  @spec expand([list()], map(), [tuple()], keyword()) :: [map()]
  def expand(rows, parts, matchers, opts \\ []) do
    masked = Keyword.get(opts, :masked, MapSet.new())

    rows
    |> Enum.reduce({%{}, []}, fn row, acc -> add_row(row, parts, masked, acc) end)
    |> then(fn {by_key, order} ->
      order
      |> Enum.reverse()
      |> Enum.map(&Map.fetch!(by_key, &1))
    end)
    |> Enum.filter(&Compile.matches?(&1.labels, matchers))
    |> Enum.map(fn s -> %{labels: s.labels, samples: samples(s.points)} end)
  end

  defp add_row(row, parts, masked, acc) do
    [name, hash, service, keys, values, t, kind, temporality, monotonic | _] = row
    t = to_int(t)
    delta? = to_int(temporality) == 1

    for {prom, part} <- Map.get(parts, name, []),
        {extra, v} <- points(part, kind, row),
        reduce: acc do
      {by_key, order} ->
        key = {prom, hash, extra}
        cumulative? = delta? and cumulative?(part, kind, to_int(monotonic))

        labels = fn ->
          prom |> base_labels(service, keys, values, masked) |> put_extra(part, extra)
        end

        put_point(by_key, order, key, {t, v}, cumulative?, labels)
    end
  end

  defp put_point(by_key, order, key, {t, v}, cumulative?, labels) do
    case by_key do
      %{^key => s} ->
        v = if cumulative?, do: Num.calc("+", s.last, v), else: v
        {Map.put(by_key, key, %{s | last: v, points: [{t, v} | s.points]}), order}

      _ ->
        {Map.put(by_key, key, %{labels: labels.(), last: v, points: [{t, v}]}), [key | order]}
    end
  end

  defp cumulative?(:value, "sum", 1), do: true
  defp cumulative?(part, _kind, _monotonic) when part in [:bucket, :sum, :count], do: true
  defp cumulative?(_part, _kind, _monotonic), do: false

  defp put_extra(labels, :bucket, le), do: Map.put(labels, "le", le)
  defp put_extra(labels, :quantile, q), do: Map.put(labels, "quantile", q)
  defp put_extra(labels, _part, _extra), do: labels

  @doc "The labels of a series: `__name__`, `job` and the point attributes (masked ones `[masked]`)."
  @spec base_labels(String.t(), String.t(), list(), list(), MapSet.t()) :: map()
  def base_labels(prom, service, keys, values, masked) do
    attrs =
      keys
      |> list()
      |> Enum.zip(list(values))
      |> Enum.sort()
      |> Enum.reduce(%{}, fn {k, v}, acc ->
        l = Compile.label_name(k)
        v = if MapSet.member?(masked, k), do: @masked, else: to_string(v)

        if v == "" or l in ["__name__", "job", "le", "quantile"] or Map.has_key?(acc, l),
          do: acc,
          else: Map.put(acc, l, v)
      end)

    labels = Map.put(attrs, "__name__", prom)
    if service in [nil, ""], do: labels, else: Map.put(labels, "job", service)
  end

  # ---- the points of one row: [{extra label value | nil, value}] ----

  defp points(:value, _kind, row), do: [{nil, Num.from(Enum.at(row, 9))}]
  defp points(:count, _kind, row), do: [{nil, Num.from(Enum.at(row, 10))}]
  defp points(:sum, _kind, row), do: [{nil, Num.from(Enum.at(row, 11))}]

  defp points(:quantile, _kind, row) do
    Enum.zip(list(Enum.at(row, 19)), list(Enum.at(row, 20)))
    |> Enum.map(fn {q, v} -> {Num.format(Num.from(q)), Num.from(v)} end)
  end

  defp points(:bucket, "exp_histogram", row) do
    [scale, zero, offset, neg_offset, neg_counts] = Enum.slice(row, 14, 5)
    counts = row |> Enum.at(13) |> list() |> Enum.map(&Num.from/1)
    neg_counts = neg_counts |> list() |> Enum.map(&Num.from/1)
    base = :math.pow(2.0, :math.pow(2.0, -to_int(scale)))

    pos =
      counts
      |> Enum.with_index(to_int(offset))
      |> Enum.map(fn {c, i} -> {bound(base, i + 1), c} end)

    neg =
      neg_counts
      |> Enum.with_index(to_int(neg_offset))
      |> Enum.map(fn {c, i} -> {Num.neg(bound(base, i)), c} end)

    cumulative([{0.0, Num.from(zero)} | neg ++ pos])
  end

  defp points(:bucket, _kind, row) do
    bounds = row |> Enum.at(12) |> list() |> Enum.map(&Num.from/1)
    counts = row |> Enum.at(13) |> list() |> Enum.map(&Num.from/1)
    # the counts past the last bound belong to +Inf
    overflow = counts |> Enum.drop(length(bounds)) |> Enum.map(&{:inf, &1})
    cumulative(Enum.zip(bounds, counts) ++ overflow)
  end

  defp bound(base, i) do
    :math.pow(base, i)
  rescue
    ArithmeticError -> :inf
  end

  defp cumulative(pairs) do
    {out, total} =
      pairs
      |> Enum.sort_by(fn {ub, _} -> Num.sort_key(ub) end)
      |> Enum.reduce({[], 0.0}, fn {ub, c}, {out, sum} ->
        sum = Num.calc("+", sum, c)
        {if(ub == :inf, do: out, else: [{Num.format(ub), sum} | out]), sum}
      end)

    Enum.reverse([{"+Inf", total} | out])
  end

  defp samples(points) do
    points
    |> Enum.reverse()
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(&List.last/1)
    |> List.to_tuple()
  end

  defp list(nil), do: []
  defp list(l) when is_list(l), do: l
  defp list(s) when is_binary(s), do: s |> Jason.decode!() |> list()

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(n) when is_binary(n), do: String.to_integer(n)
  defp to_int(_), do: 0
end
