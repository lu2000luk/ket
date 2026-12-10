defmodule Ket.Obs.LogQL.Metrics do
  @moduledoc """
  LogQL metric evaluation (21 §5.3.3) over per-stream points, the same for lines read one by one and for counts
  the store grouped into buckets: a point is `{ts_ms, count, bytes, value}` (a bucket's point sits at its end, and
  the buckets tile every range window exactly). `eval/3` takes the expression, the points of its range function's
  streams and the evaluation times, and answers `%{labels => [{t_ms, value}]}`.

  Range functions see the window `(t - range, t]`; an empty window has no sample. Vector aggregations (`sum`,
  `avg`, `min`, `max`, `count`, `stddev`, `stdvar`, `topk`, `bottomk`) group by `by`/`without`, binary operators
  take a number on one side (comparisons filter, or answer 0/1 with `bool`).
  """

  @doc "The one range function of an expression."
  @spec range_node(tuple()) :: tuple() | nil
  def range_node({:range, _, _, _, _, _} = r), do: r
  def range_node({kind, _n}) when kind in [:num, :vector], do: nil
  def range_node({:agg, _op, _g, _p, inner}), do: range_node(inner)
  def range_node({:bin, _op, {:num, _}, b, _}), do: range_node(b)
  def range_node({:bin, _op, a, _b, _}), do: range_node(a)

  @doc """
  Evaluates `expr` at `times`: `points` is `%{labels => [{ts_ms, count, bytes, value}]}` (sorted by time) of
  the range function's streams after its pipeline.
  """
  @spec eval(tuple(), map(), [integer()]) :: %{map() => [{integer(), float()}]}
  def eval({:range, fun, _log, range_ms, param, grouping}, points, times) do
    points
    |> group_points(grouping)
    |> Map.new(fn {labels, ps} -> {labels, windows(fun, param, ps, times, range_ms)} end)
    |> Map.reject(fn {_l, samples} -> samples == [] end)
  end

  # a constant (`vector(n)`): one series without labels
  def eval({kind, n}, _points, times) when kind in [:num, :vector],
    do: %{%{} => Enum.map(times, &{&1, n * 1.0})}

  def eval({:agg, op, grouping, param, inner}, points, times) do
    inner |> eval(points, times) |> aggregate(op, grouping, param)
  end

  def eval({:bin, op, {:num, n}, b, bool?}, points, times),
    do: b |> eval(points, times) |> scalar_op(op, n, :left, bool?)

  def eval({:bin, op, a, {:num, n}, bool?}, points, times),
    do: a |> eval(points, times) |> scalar_op(op, n, :right, bool?)

  # `by`/`without` on an unwrapped range function merges the streams of a group first
  defp group_points(points, nil), do: points

  defp group_points(points, grouping) do
    points
    |> Enum.group_by(fn {labels, _} -> project(labels, grouping) end, &elem(&1, 1))
    |> Map.new(fn {labels, lists} ->
      {labels, lists |> Enum.concat() |> Enum.sort_by(&elem(&1, 0))}
    end)
  end

  defp project(labels, {:by, ls}), do: Map.take(labels, ls)
  defp project(labels, {:without, ls}), do: Map.drop(labels, ls)

  # ---- range windows ----

  defp windows(fun, param, points, times, range_ms) do
    arr = List.to_tuple(points)
    n = tuple_size(arr)
    secs = range_ms / 1000

    {samples, _} =
      Enum.flat_map_reduce(times, {0, 0}, fn t, {lo, hi} ->
        lo = advance(arr, n, lo, t - range_ms)
        hi = advance(arr, n, max(hi, lo), t)

        case hi - lo do
          0 -> {[], {lo, hi}}
          _ -> {[{t, range_value(fun, param, slice(arr, lo, hi), secs)}], {lo, hi}}
        end
      end)

    Enum.reject(samples, fn {_t, v} -> v == nil end)
  end

  # first index whose time is past `bound`
  defp advance(arr, n, i, bound) do
    if i < n and elem(elem(arr, i), 0) <= bound, do: advance(arr, n, i + 1, bound), else: i
  end

  defp slice(arr, lo, hi), do: for(i <- lo..(hi - 1)//1, do: elem(arr, i))

  defp range_value("count_over_time", _p, w, _secs), do: sum(w, 1)

  defp range_value("rate", _p, w, secs),
    do: if(unwrapped?(w), do: sum(w, 3) / secs, else: sum(w, 1) / secs)

  defp range_value("bytes_over_time", _p, w, _secs), do: sum(w, 2)
  defp range_value("bytes_rate", _p, w, secs), do: sum(w, 2) / secs
  defp range_value("sum_over_time", _p, w, _secs), do: sum(w, 3)
  defp range_value("avg_over_time", _p, w, _secs), do: sum(w, 3) / length(w)
  defp range_value("min_over_time", _p, w, _secs), do: w |> values() |> Enum.min()
  defp range_value("max_over_time", _p, w, _secs), do: w |> values() |> Enum.max()
  defp range_value("first_over_time", _p, w, _secs), do: w |> hd() |> elem(3)
  defp range_value("last_over_time", _p, w, _secs), do: w |> List.last() |> elem(3)
  defp range_value("stdvar_over_time", _p, w, _secs), do: stdvar(values(w))
  defp range_value("stddev_over_time", _p, w, _secs), do: :math.sqrt(stdvar(values(w)))
  defp range_value("quantile_over_time", q, w, _secs), do: quantile(q, values(w))

  defp unwrapped?([{_, _, _, v} | _]), do: v != nil

  defp sum(w, i), do: Enum.reduce(w, 0, &(elem(&1, i) + &2)) * 1.0
  defp values(w), do: Enum.map(w, &elem(&1, 3))

  defp stdvar(vs) do
    n = length(vs)
    mean = Enum.sum(vs) / n
    Enum.reduce(vs, 0.0, &((&1 - mean) * (&1 - mean) + &2)) / n
  end

  @doc false
  # Prometheus' quantile: linear interpolation between the closest ranks
  def quantile(q, vs) do
    sorted = vs |> Enum.sort() |> List.to_tuple()
    n = tuple_size(sorted)
    rank = q * (n - 1)
    lo = max(0, floor(rank))
    hi = min(n - 1, lo + 1)
    w = rank - lo
    elem(sorted, lo) * (1 - w) + elem(sorted, hi) * w
  end

  # ---- vector aggregation ----

  defp aggregate(series, op, grouping, k) when op in ["topk", "bottomk"] do
    by_time = samples_by_time(series)

    by_time
    |> Enum.flat_map(fn {t, samples} ->
      samples
      |> Enum.group_by(fn {labels, _v} -> project(labels, grouping || {:by, []}) end)
      |> Enum.flat_map(fn {_g, group} -> pick(group, op, k) end)
      |> Enum.map(fn {labels, v} -> {labels, {t, v}} end)
    end)
    |> collect()
  end

  defp aggregate(series, op, grouping, _param) do
    series
    |> samples_by_time()
    |> Enum.flat_map(fn {t, samples} ->
      samples
      |> Enum.group_by(
        fn {labels, _v} -> project(labels, grouping || {:by, []}) end,
        &elem(&1, 1)
      )
      |> Enum.map(fn {g, vs} -> {g, {t, agg_value(op, vs)}} end)
    end)
    |> collect()
  end

  defp pick(group, "topk", k), do: group |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(k)
  defp pick(group, "bottomk", k), do: group |> Enum.sort_by(&elem(&1, 1), :asc) |> Enum.take(k)

  defp agg_value("sum", vs), do: Enum.sum(vs) * 1.0
  defp agg_value("avg", vs), do: Enum.sum(vs) / length(vs)
  defp agg_value("min", vs), do: Enum.min(vs) * 1.0
  defp agg_value("max", vs), do: Enum.max(vs) * 1.0
  defp agg_value("count", vs), do: length(vs) * 1.0
  defp agg_value("stdvar", vs), do: stdvar(vs)
  defp agg_value("stddev", vs), do: :math.sqrt(stdvar(vs))

  defp samples_by_time(series) do
    series
    |> Enum.flat_map(fn {labels, samples} ->
      Enum.map(samples, fn {t, v} -> {t, {labels, v}} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
  end

  defp collect(pairs) do
    pairs
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {labels, samples} -> {labels, Enum.sort(samples)} end)
  end

  # ---- binary operators with a number ----

  @cmp ~w(== != > >= < <=)

  defp scalar_op(series, op, n, side, bool?) do
    series
    |> Map.new(fn {labels, samples} ->
      {labels,
       Enum.flat_map(samples, fn {t, v} ->
         {a, b} = if side == :left, do: {n, v}, else: {v, n}
         apply_op(op, a, b, v, bool?) |> Enum.map(&{t, &1})
       end)}
    end)
    |> Map.reject(fn {_l, samples} -> samples == [] end)
  end

  # a comparison keeps the vector's own value, or answers 1/0 with bool
  defp apply_op(op, a, b, v, bool?) when op in @cmp do
    hit = compare(op, a, b)

    cond do
      bool? -> [if(hit, do: 1.0, else: 0.0)]
      hit -> [v]
      true -> []
    end
  end

  defp apply_op(op, a, b, _v, _bool?), do: arith(op, a, b)

  defp compare("==", a, b), do: a == b
  defp compare("!=", a, b), do: a != b
  defp compare(">", a, b), do: a > b
  defp compare(">=", a, b), do: a >= b
  defp compare("<", a, b), do: a < b
  defp compare("<=", a, b), do: a <= b

  defp arith("+", a, b), do: [a + b]
  defp arith("-", a, b), do: [a - b]
  defp arith("*", a, b), do: [a * b]
  defp arith("/", _a, b) when b == 0, do: []
  defp arith("/", a, b), do: [a / b]
  defp arith("%", _a, b) when b == 0, do: []
  defp arith("%", a, b), do: [:math.fmod(a, b)]

  defp arith("^", a, b) do
    [:math.pow(a, b)]
  rescue
    ArithmeticError -> []
  end
end
