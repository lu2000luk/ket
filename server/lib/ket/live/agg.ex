defmodule Ket.Live.Agg do
  @moduledoc """
  Partial aggregates of live boards (26 §16.1): what a node folds from its ingest per subscription, step bucket and
  group, what it sends at each tick, and what the subscriber's node merges.

  A partial is `{min, max, sum, count, last_ts, last, hist}`: `hist` is a `Ket.Krm.Sketch` when the subscription
  asked for p95, else nil. Merging is associative and commutative (min, max, sums, the newest `last` by its
  timestamp, sketches merged), so partials folded on any number of nodes merge to the partial of all their points
  on one node.

  Deltas are `%{bucket_ms => %{group => partial}}`, `group` the map of the subscription's `by` labels.
  """

  alias Ket.Krm.Sketch

  @aggs ~w(avg min max sum count last p95)

  @type partial ::
          {float(), float(), float(), non_neg_integer(), integer(), float(), Sketch.t() | nil}
  @type deltas :: %{integer() => %{map() => partial()}}

  @doc "The aggregations a live subscription takes."
  def aggs, do: @aggs

  @doc "The partial of one point."
  @spec new(integer(), number(), boolean()) :: partial()
  def new(ts, v, p95?) do
    v = v * 1.0
    {v, v, v, 1, ts, v, if(p95?, do: Sketch.from_values([v]))}
  end

  @doc "Merges two partials."
  @spec merge(partial(), partial()) :: partial()
  def merge({mn1, mx1, s1, c1, t1, l1, h1}, {mn2, mx2, s2, c2, t2, l2, h2}) do
    {t, l} = if t2 >= t1, do: {t2, l2}, else: {t1, l1}
    {min(mn1, mn2), max(mx1, mx2), s1 + s2, c1 + c2, t, l, hist(h1, h2)}
  end

  defp hist(nil, h), do: h
  defp hist(h, nil), do: h
  defp hist(a, b), do: Sketch.merge(a, b)

  @doc "The value of a partial under `agg` (nil when it cannot answer, e.g. p95 without a sketch)."
  @spec value(partial(), String.t()) :: float() | nil
  def value({_, _, s, c, _, _, _}, "avg"), do: s / c
  def value({mn, _, _, _, _, _, _}, "min"), do: mn
  def value({_, mx, _, _, _, _, _}, "max"), do: mx
  def value({_, _, s, _, _, _, _}, "sum"), do: s
  def value({_, _, _, c, _, _, _}, "count"), do: c * 1.0
  def value({_, _, _, _, _, l, _}, "last"), do: l
  def value({mn, mx, _, _, _, _, h}, "p95") when h != nil, do: Sketch.quantile(h, 0.95, mn, mx)
  def value(_partial, _agg), do: nil

  @doc """
  Folds `points` (`{ts_ms, value, labels}`) for a subscription (`step_ms`, `by` labels, `p95`): its deltas.
  """
  @spec fold([{integer(), number(), map()}], map()) :: deltas()
  def fold(points, %{step_ms: step, by: by, p95: p95?}) do
    Enum.reduce(points, %{}, fn {ts, v, labels}, acc ->
      b = ts - rem(ts, step)
      g = group(labels, by)
      p = new(ts, v, p95?)
      Map.update(acc, b, %{g => p}, fn gs -> Map.update(gs, g, p, &merge(&1, p)) end)
    end)
  end

  @doc "The group of a label set: its `by` labels (a missing one is \"\")."
  @spec group(map(), [String.t()]) :: map()
  def group(labels, by), do: Map.new(by, &{&1, Map.get(labels, &1, "")})

  @doc "Merges deltas `b` into `a`."
  @spec merge_deltas(deltas(), deltas()) :: deltas()
  def merge_deltas(a, b) do
    Map.merge(a, b, fn _bucket, ga, gb -> Map.merge(ga, gb, fn _g, x, y -> merge(x, y) end) end)
  end

  @doc """
  Series of deltas under `agg`, only buckets in `buckets` (all when nil): `[%{labels, points: [[ts, v]]}]`, groups
  and points sorted.
  """
  @spec series(deltas(), String.t(), Enumerable.t() | nil) :: [map()]
  def series(deltas, agg, buckets \\ nil) do
    keep = if buckets, do: Map.take(deltas, Enum.to_list(buckets)), else: deltas

    keep
    |> Enum.flat_map(fn {b, groups} ->
      Enum.map(groups, fn {g, p} -> {g, [b, value(p, agg)]} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {g, points} -> %{labels: g, points: Enum.sort(points)} end)
    |> Enum.sort_by(& &1.labels)
  end

  @doc """
  Groups stored series (`[%{labels, points: [[ts, v]]}]`, as a backfill reads them) by `by` labels and combines
  the values at each timestamp with `agg`: sum and count add, min and max keep theirs, avg, last and p95 average
  (a p95 across series is approximate). nil values are skipped; a timestamp with only nils (a gap) stays nil.
  """
  @spec group_series([map()], [String.t()], String.t()) :: [map()]
  def group_series(series, by, agg) do
    series
    |> Enum.group_by(&group(&1.labels, by))
    |> Enum.map(fn {g, ss} ->
      points =
        ss
        |> Enum.flat_map(& &1.points)
        |> Enum.group_by(&hd/1, &List.last/1)
        |> Enum.map(fn {ts, vs} -> [ts, combine(Enum.reject(vs, &is_nil/1), agg)] end)
        |> Enum.sort()

      %{labels: g, points: points}
    end)
    |> Enum.sort_by(& &1.labels)
  end

  defp combine([], _agg), do: nil
  defp combine(vs, agg) when agg in ["sum", "count"], do: Enum.sum(vs) * 1.0
  defp combine(vs, "min"), do: Enum.min(vs) * 1.0
  defp combine(vs, "max"), do: Enum.max(vs) * 1.0
  defp combine(vs, _avg), do: Enum.sum(vs) / length(vs)
end
