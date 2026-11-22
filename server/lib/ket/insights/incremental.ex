defmodule Ket.Insights.Incremental do
  @moduledoc """
  Incremental refresh of trends (02 §10.8 [added]): the buckets of a trends result are kept per query, and a
  recompute (cache miss after the TTL, or `refresh`) re-reads only the buckets from `now - 2 × interval` on and
  merges them with the kept older ones.

  Applies to trends without breakdown or comparison whose range starts relative to now and ends now (`-30d` to
  now: the dashboard case), where a bucket that closed two intervals ago does not change any more except for
  late events, which the next full run (the kept buckets expire after 24 h) picks up. A breakdown is excluded
  because its top values are chosen over the whole range, and cumulative display because its uniques count each
  actor once over the whole range. When the range start is not a bucket start (`-30d` by week, or a half-hour
  timezone by hour), the first bucket is partial and moves with the clock, so `tail` answers `:full`.

  Per run: `front` is the first bucket of the full range now (a table-less ClickHouse call of the range
  expressions), `boundary` the first kept bucket at or after `now - 2 × interval` (bucket starts come from the
  kept result, so local midnights and DST stay ClickHouse's). Kept rows `front ≤ ts < boundary` plus the rows of
  the tail statement (`from` = `boundary`, same `to`) make the result; `meta.incremental` is `%{from: boundary}`.
  """
  alias Ket.Query.{Range, Result}

  @cache :ket_insights_results
  @keep_ms 86_400_000

  @doc "Whether the AST (validated, with its `prep`) qualifies."
  @spec eligible?(map, map) :: boolean
  def eligible?(ast, prep) do
    # cumulative uniques count each actor in its first bucket of the whole range, which a tail cannot know
    ast.kind == "trends" and ast.breakdown == nil and ast.compare == nil and
      not match?(%{trends: %{display: "cumulative"}}, ast) and
      match?({{:rel, _, _}, :now}, prep.range)
  end

  @doc """
  Runs the statement through the kept buckets of `key`. `full` computes the whole range; `tail.(boundary_ts)`
  returns `{:ok, {%Result{}, front_ts}}` for the range from `boundary_ts` (or `:full` to run `full`); `unit` the interval; `now` the clock.
  """
  @spec run(
          binary,
          (-> {:ok, Result.t()} | {:error, term}),
          (integer -> {:ok, {Result.t(), integer}} | :full | {:error, term}),
          String.t(),
          DateTime.t(),
          String.t()
        ) :: {:ok, Result.t()} | {:error, term}
  def run(key, full, tail, unit, now, env_id) do
    now_s = DateTime.to_unix(now)

    with {:ok, kept} <- kept(key, now),
         {:ok, boundary} <- boundary(kept.rows, now_s, unit),
         {:ok, {t, front}} <- tail.(boundary) do
      old = for [_, _, ts | _] = r <- kept.rows, ts >= front and ts < boundary, do: r
      rows = Enum.sort_by(old ++ t.rows, fn [s, bd, ts | _] -> {s, bd, ts} end)
      # `at` stays the last full run's, so the full re-read still comes 24 h after it
      store(key, rows, kept.at, now, env_id)
      {:ok, %{t | rows: rows, meta: Map.put(t.meta, :incremental, %{from: boundary})}}
    else
      :full ->
        with {:ok, r} <- full.() do
          store(key, r.rows, now, now, env_id)
          {:ok, r}
        end

      error ->
        error
    end
  end

  defp kept(key, now) do
    case Cachex.get(@cache, {:inc, key}) do
      {:ok, {_, %{rows: [_ | _], at: at} = k, _}} ->
        age = DateTime.diff(now, at, :millisecond)
        if age >= 0 and age < @keep_ms, do: {:ok, k}, else: :full

      _ ->
        :full
    end
  end

  defp boundary(rows, now_s, unit) do
    secs = Range.unit_secs(unit)
    tss = rows |> Enum.map(fn [_, _, ts | _] -> ts end) |> Enum.uniq() |> Enum.sort()

    cond do
      List.last(tss) < now_s - 3 * secs -> :full
      b = Enum.find(tss, &(&1 >= now_s - 2 * secs)) -> {:ok, b}
      true -> {:ok, List.last(tss)}
    end
  end

  defp store(key, rows, at, now, env_id) do
    v = %{rows: rows, at: at}
    ttl = max(@keep_ms - DateTime.diff(now, at, :millisecond), 1)
    Cachex.put(@cache, {:inc, key}, {:erlang.external_size(v), v, env_id}, expire: ttl)
  end
end
