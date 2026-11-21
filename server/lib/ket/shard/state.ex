defmodule Ket.Shard.State do
  @moduledoc """
  Operations on one key's state, run serialized at its owner through `Ket.Shard.run/3`: each takes the state first and
  returns `{reply, state}`. Later steps add their own modules the same way (UserKV, hook dispatch, identity).

  The state is a map. Persisted fields: `:c` counters (`name => integer`), `:v` versioned values
  (`field => {value, version}`), `:i` idem replies (the last 64), `:k` pinned idem replies (kept by the partition) and `:u` the recent
  hooked-event uuids (`Ket.Shard.Events`; hooked-event counters are `:c` entries named `"e:" <> event`). Volatile fields, never flushed and empty
  after a handoff: `:a` activity since the profile was fetched, `:p` the profile cache.
  """

  @volatile [:a, :p]
  @profile_ttl_ms 300_000
  @fill_ms 5_000

  @doc "The part of the state the store keeps."
  def persisted(state), do: Map.drop(state, @volatile)

  def incr(state, name, by) when is_integer(by) do
    n = Map.get(field(state, :c), name, 0) + by
    {{:ok, n}, put(state, :c, name, n)}
  end

  def count(state, name), do: {{:ok, Map.get(field(state, :c), name, 0)}, state}

  def fetch(state, name), do: {{:ok, Map.get(field(state, :v), name)}, state}

  def cas(state, name, expect, value) do
    current =
      case Map.get(field(state, :v), name) do
        {_, version} -> version
        nil -> 0
      end

    if current == expect do
      {{:ok, expect + 1}, put(state, :v, name, {value, expect + 1})}
    else
      error = Ket.Error.new(:conflict, "version mismatch", %{version: current})
      {{:error, error}, state}
    end
  end

  @doc "Adds `[{event, count, last_ts}]` to the volatile activity."
  def activity(state, events) do
    a =
      Enum.reduce(events, Map.get(state, :a, %{counts: %{}, last_ts: nil}), fn {event, n, ts},
                                                                               a ->
        %{counts: Map.update(a.counts, event, n, &(&1 + n)), last_ts: later(a.last_ts, ts)}
      end)

    {:ok, Map.put(state, :a, a)}
  end

  @doc "`{:ok, profile}` when cached, `:fill` for the one caller that should fetch it, `:miss` while a fetch runs."
  def profile(state, now) do
    case Map.get(state, :p) do
      {:ok, profile, at} when now - at < @profile_ttl_ms ->
        {{:ok, with_activity(profile, Map.get(state, :a))}, state}

      {:filling, at} when now - at < @fill_ms ->
        {:miss, state}

      _ ->
        {:fill, Map.put(state, :p, {:filling, now})}
    end
  end

  # shortcut: activity is reset when the profile arrives, so events still in the CH batcher at fetch time are not
  # counted until the next fetch (≤ 5 min); keep per-event watermarks if flags need them exact
  def put_profile(state, profile, now),
    do: {:ok, state |> Map.put(:p, {:ok, profile, now}) |> Map.delete(:a)}

  defp with_activity(profile, nil), do: profile

  defp with_activity(profile, a) do
    profile
    |> Map.update(:event_counts, a.counts, &Map.merge(&1, a.counts, fn _, x, y -> x + y end))
    |> Map.update(:last_seen, a.last_ts, &later(&1, a.last_ts))
  end

  defp later(nil, b), do: b
  defp later(a, nil), do: a
  defp later(a, b), do: max(a, b)

  @doc "Empties counters and values and returns them (the source half of `Ket.Shard.merge_user/4`)."
  def take(state),
    do: {{:ok, Map.take(state, [:c, :v])}, Map.drop(state, [:c, :v, :a, :p])}

  @doc "Adds taken counters; copies taken values the state lacks (the target wins, 02 §9.5)."
  def absorb(state, taken) do
    c = Map.merge(field(state, :c), Map.get(taken, :c, %{}), fn _, x, y -> x + y end)
    v = Map.merge(Map.get(taken, :v, %{}), field(state, :v))
    {{:ok, :merged}, state |> Map.put(:c, c) |> Map.put(:v, v)}
  end

  @doc "Drops a pinned idem reply (see `Ket.Shard.merge_user/4`)."
  def forget(state, idem), do: {:ok, Map.update(state, :k, [], &List.keydelete(&1, idem, 0))}

  defp field(state, f), do: Map.get(state, f, %{})
  defp put(state, f, k, v), do: Map.put(state, f, Map.put(field(state, f), k, v))
end
