defmodule Ket.Query.Funnels.Oracle do
  @moduledoc """
  Elixir reference implementation of the ordered/strict funnel fold (11 §4.3, §8), written from the rule in
  `Ket.Query.Funnels`' moduledoc, not from its SQL: the differential oracle for ClickHouse `arrayFold`, DuckDB
  `list_reduce` and the Doris `ket_funnel` UDAF.

  Per level `i` (1-based: step `i - 1` done) the state holds the live attempt that reached it and the last
  attempt that ever did (`reached`). For an event `(ts, mask)` (bit `k < n` = step `k`, bit `n + j` = exclusion
  `j`), from the previous state:

    * level 1: a first-step event starts a new attempt `[ts]` (the latest start wins);
    * level `i > 1`: a step `i - 1` event extends the live attempt of level `i - 1` when that attempt started at
      most `window_ms` before (inclusive);
    * otherwise the level keeps its live attempt, except in `strict` order (any other event breaks it) and when
      the event carries an exclusion that spans the level (`from_step + 1 <= i <= to_step`);
    * `reached` takes the new live attempt when there is one.

  Events are taken sorted by `(ts, mask)`, as the SQL sorts them. The result is `{level, times}`: the furthest
  level reached and that attempt's step timestamps.
  """

  import Bitwise

  @type funnel :: %{
          order: String.t(),
          window_ms: non_neg_integer,
          exclusions: [%{from_step: non_neg_integer, to_step: non_neg_integer}]
        }

  @doc "Runs the fold over `events` (`[{ts_ms, mask}]`) for `n` steps."
  @spec fold([{non_neg_integer, non_neg_integer}], pos_integer, funnel) ::
          {non_neg_integer, [non_neg_integer]}
  def fold(events, n, f) do
    xm = for i <- 1..n, do: excl_mask(i, f.exclusions, n)
    init = List.duplicate({[], []}, n)

    st = events |> Enum.sort() |> Enum.reduce(init, &step(&1, &2, n, f, xm))
    level = Enum.count(st, fn {_, reached} -> reached != [] end)
    {level, if(level == 0, do: [], else: st |> Enum.at(level - 1) |> elem(1))}
  end

  defp step({t, m}, acc, n, f, xm) do
    for i <- 1..n do
      {live, reached} = Enum.at(acc, i - 1)
      nc = advance(i, t, m, acc, f) || keep(live, m, f.order, Enum.at(xm, i - 1))
      {nc, if(nc != [], do: nc, else: reached)}
    end
  end

  defp advance(1, t, m, _acc, _f), do: if(bit?(m, 0), do: [t])

  defp advance(i, t, m, acc, f) do
    {prev, _} = Enum.at(acc, i - 2)
    if bit?(m, i - 1) and prev != [] and t <= hd(prev) + f.window_ms, do: prev ++ [t]
  end

  defp keep(_live, _m, "strict", _xm), do: []
  defp keep(live, m, _order, xm), do: if(band(m, xm) != 0, do: [], else: live)

  defp bit?(m, b), do: band(bsr(m, b), 1) == 1

  @doc "The exclusion bits that break a live attempt at level `i`."
  def excl_mask(i, exclusions, n) do
    exclusions
    |> Enum.with_index()
    |> Enum.reduce(0, fn {e, j}, acc ->
      if e.from_step + 1 <= i and i <= e.to_step, do: bor(acc, bsl(1, n + j)), else: acc
    end)
  end

  @doc """
  `count` generated funnels from `seed` (deterministic): `%{events, n, funnel, expected}`. Timestamps fall on a
  coarse grid so ties, window edges (inclusive) and restarts happen often; some events match nothing.
  """
  def generate(seed, count) do
    {list, _} =
      Enum.map_reduce(1..count, :rand.seed_s(:exsss, {seed, 19, 92}), fn _, s -> one(s) end)

    list
  end

  defp one(s) do
    {n, s} = pick(s, 2..4)
    {order, s} = pick(s, ["ordered", "strict"])
    {window_ms, s} = pick(s, [500, 1_000, 2_500, 10_000])
    {n_excl, s} = pick(s, 0..2)

    {exclusions, s} =
      Enum.map_reduce(List.duplicate(nil, n_excl), s, fn _, s -> exclusion(s, n) end)

    {len, s} = pick(s, 0..14)
    bits = n + length(exclusions)
    {events, s} = Enum.map_reduce(List.duplicate(nil, len), s, fn _, s -> event(s, bits) end)
    f = %{order: order, window_ms: window_ms, exclusions: exclusions}
    {%{events: events, n: n, funnel: f, expected: fold(events, n, f)}, s}
  end

  defp exclusion(s, n) do
    {from, s} = pick(s, 0..(n - 2))
    {to, s} = pick(s, (from + 1)..(n - 1))
    {%{from_step: from, to_step: to}, s}
  end

  defp event(s, bits) do
    {slot, s} = pick(s, 0..24)
    {kind, s} = pick(s, [:one, :one, :one, :none, :multi])

    {mask, s} =
      case kind do
        :none ->
          {0, s}

        :one ->
          {b, s} = pick(s, 0..(bits - 1))
          {bsl(1, b), s}

        :multi ->
          {x, s} = pick(s, 1..(bsl(1, bits) - 1))
          {x, s}
      end

    {{slot * 500, mask}, s}
  end

  defp pick(s, %Range{} = r), do: pick(s, Enum.to_list(r))

  defp pick(s, list) do
    {i, s} = :rand.uniform_s(length(list), s)
    {Enum.at(list, i - 1), s}
  end

  @doc "The generated funnels as JSON for the other implementations' golden runners (the Doris UDAF, #197)."
  def to_json(funnels) do
    # keys in a fixed order: map key order follows atom indices since OTP 26, so it differs between runs
    funnels
    |> Enum.map(fn %{events: evs, n: n, funnel: f, expected: {level, times}} ->
      [
        events: Enum.map(evs, &Tuple.to_list/1),
        n: n,
        order: f.order,
        window_ms: f.window_ms,
        exclusions: Enum.map(f.exclusions, &[&1.from_step, &1.to_step]),
        excl_masks: for(i <- 1..n, do: excl_mask(i, f.exclusions, n)),
        level: level,
        times: times
      ]
      |> Jason.OrderedObject.new()
    end)
    |> Jason.encode!(pretty: true)
  end
end
