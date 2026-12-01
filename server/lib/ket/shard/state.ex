defmodule Ket.Shard.State do
  @moduledoc """
  Operations on one key's state, run serialized at its owner through `Ket.Shard.run/3`: each takes the state first and
  returns `{reply, state}`. Later steps add their own modules the same way (UserKV, hook dispatch, identity).

  The state is a map. Persisted fields: `:c` counters (`name => integer`), `:v` versioned values
  (`field => {value, version}`), `:i` idem replies (the last 64), `:k` pinned idem replies (kept by the partition) and `:u` the recent
  hooked-event uuids of the last minutes (`Ket.Shard.Events`; hooked-event counters are `:c` entries named `"e:" <> event`), `:s` absorbed
  event counters waiting for their seed. Volatile fields, never flushed and empty after a handoff: `:a` activity since the profile was
  fetched, `:p` the profile cache, `:w` the full recent hooked-event uuid set, `:cm` an unstored AI conversation's entry
  (`Ket.AI.Conversations`, "Store conversations" off).
  """

  @volatile [:a, :p, :w, :cm]
  @profile_ttl_ms 300_000
  @fill_ms 5_000

  @doc "The part of the state the store keeps."
  def persisted(state), do: Map.drop(state, @volatile)

  def incr(state, name, by) when is_integer(by) do
    n = Map.get(field(state, :c), name, 0) + by
    {{:ok, n}, put(state, :c, name, n)}
  end

  def count(state, name),
    do: {{:ok, Map.get(field(state, :c), name, Map.get(field(state, :s), name, 0))}, state}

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
    do: {{:ok, Map.take(state, [:c, :v, :s])}, Map.drop(state, [:c, :v, :s, :a, :p])}

  @doc """
  Adds taken counters; copies taken values the state lacks (the target wins, 02 §9.5). A hooked-event counter
  (`"e:"` prefix) the target has not created yet goes to `:s` instead, so the target is still seeded from its own
  stored history (by derived user id) and the taken count is added then (`Ket.Shard.Events`).
  """
  def absorb(state, taken) do
    own = field(state, :c)

    {pending, add} =
      taken
      |> Map.get(:c, %{})
      |> Map.merge(Map.get(taken, :s, %{}), &sum/3)
      |> Map.split_with(fn {k, _} -> String.starts_with?(k, "e:") and not is_map_key(own, k) end)

    c = Map.merge(own, add, &sum/3)
    s = Map.merge(field(state, :s), pending, &sum/3)
    v = Map.merge(Map.get(taken, :v, %{}), field(state, :v))
    state = state |> Map.put(:c, c) |> Map.put(:v, v)
    {{:ok, :merged}, if(s == %{}, do: state, else: Map.put(state, :s, s))}
  end

  defp sum(_, x, y), do: x + y

  @doc "Drops a pinned idem reply (see `Ket.Shard.merge_user/4`)."
  def forget(state, idem), do: {:ok, Map.update(state, :k, [], &List.keydelete(&1, idem, 0))}

  defp field(state, f), do: Map.get(state, f, %{})
  defp put(state, f, k, v), do: Map.put(state, f, Map.put(field(state, f), k, v))
end
