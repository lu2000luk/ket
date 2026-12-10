defmodule Ket.Krm.Sketch do
  @moduledoc """
  The `hist` sketch of `krm_rollups` (26 §12.1–§12.2): a relative-error histogram (DDSketch-style) with at most 128
  counters, so a quantile read from it is within 2 % of the true value for positive values.

    * Counter 0 counts values ≤ 0. Counter `i` (1..127) counts values in `(γ^(k-1), γ^k]` with `k = offset + i` and
      `γ = (1 + α) / (1 - α)`, `α = 0.02`; its representative `2γ^k / (γ + 1)` is within `α` of every value in it.
    * When the positive values span more than 127 counters, the lowest ones collapse into counter 1, so low
      quantiles lose precision first and p95 keeps it.
    * Stored as `{offset, counts}` (`hist_offset`, `hist`) with trailing zeros dropped. `merge/2` aligns offsets, so
      any two sketches merge exactly; a merge is an element-wise sum when the offsets are equal.

  Reads clamp a quantile to the known `[min, max]` of the bucket's values (`quantile/4`).

  Its own top-level boundary (no deps): `Ket.Live` merges live p95s with it, and `Ket.Krm` depends on `Ket.Live`.
  """
  use Boundary, top_level?: true, deps: [], exports: []

  @alpha 0.02
  @gamma (1 + @alpha) / (1 - @alpha)
  @log_gamma :math.log(@gamma)
  @slots 127

  @type t :: {integer(), [non_neg_integer()]}

  @doc "The empty sketch."
  @spec new() :: t()
  def new, do: {0, []}

  @doc "The relative accuracy (2 %)."
  def alpha, do: @alpha

  @doc "A sketch of `values` (numbers), each weighted 1, or `{value, weight}` pairs."
  @spec from_values([number() | {number(), non_neg_integer()}]) :: t()
  def from_values(values) do
    {zero, keys} =
      Enum.reduce(values, {0, %{}}, fn v, {z, m} ->
        {v, w} = weighted(v)

        if v > 0,
          do: {z, Map.update(m, key(v), w, &(&1 + w))},
          else: {z + w, m}
      end)

    build(zero, keys)
  end

  defp weighted({v, w}), do: {v, w}
  defp weighted(v), do: {v, 1}

  @doc "Merges two sketches."
  @spec merge(t(), t()) :: t()
  def merge(a, b) do
    {za, ka} = expand(a)
    {zb, kb} = expand(b)
    build(za + zb, Map.merge(ka, kb, fn _, x, y -> x + y end))
  end

  @doc "Merges a list of sketches."
  @spec merge_all([t()]) :: t()
  def merge_all(list), do: Enum.reduce(list, new(), &merge(&2, &1))

  @doc "The number of values in the sketch."
  @spec count(t()) :: non_neg_integer()
  def count({_, counts}), do: Enum.sum(counts)

  @doc """
  The `q` quantile (nearest rank: the value at rank `ceil(q × n)`), clamped to `[min, max]` when given; nil for an
  empty sketch.
  """
  @spec quantile(t(), float(), number() | nil, number() | nil) :: float() | nil
  def quantile(sketch, q, lo \\ nil, hi \\ nil) do
    {offset, counts} = sketch
    n = Enum.sum(counts)

    if n == 0 do
      nil
    else
      rank = max(1, ceil(q * n))

      counts
      |> Enum.with_index()
      |> Enum.reduce_while(0, &find_rank(&1, &2, rank))
      |> then(fn {:at, i} -> value(offset, i) end)
      |> clamp(lo, hi)
    end
  end

  defp find_rank({c, i}, seen, rank) when seen + c >= rank, do: {:halt, {:at, i}}
  defp find_rank({c, _i}, seen, _rank), do: {:cont, seen + c}

  defp value(_offset, 0), do: 0.0
  defp value(offset, i), do: 2 * :math.pow(@gamma, offset + i) / (@gamma + 1)

  defp clamp(v, lo, hi) do
    v = if is_number(lo), do: max(v, lo * 1.0), else: v
    if is_number(hi), do: min(v, hi * 1.0), else: v
  end

  # the smallest k with v <= γ^k; the epsilon keeps an exact power of γ in its own counter
  defp key(v), do: ceil(:math.log(v) / @log_gamma - 1.0e-9)

  defp expand({offset, counts}) do
    case counts do
      [] ->
        {0, %{}}

      [zero | rest] ->
        keys =
          rest
          |> Enum.with_index(1)
          |> Enum.reject(fn {c, _} -> c == 0 end)
          |> Map.new(fn {c, i} -> {offset + i, c} end)

        {zero, keys}
    end
  end

  defp build(zero, keys) when map_size(keys) == 0, do: trim({0, [zero]})

  defp build(zero, keys) do
    {lo, hi} = Enum.min_max(Map.keys(keys))
    # collapse the lowest counters so the range fits in 127 slots
    floor_k = max(lo, hi - @slots + 1)

    keys =
      Enum.reduce(keys, %{}, fn {k, c}, acc -> Map.update(acc, max(k, floor_k), c, &(&1 + c)) end)

    offset = floor_k - 1
    counts = for i <- 1..(hi - offset), do: Map.get(keys, offset + i, 0)
    trim({offset, [zero | counts]})
  end

  defp trim({offset, counts}) do
    case counts |> Enum.reverse() |> Enum.drop_while(&(&1 == 0)) |> Enum.reverse() do
      [] -> {0, []}
      c -> {offset, c}
    end
  end
end
