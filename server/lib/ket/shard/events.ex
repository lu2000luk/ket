defmodule Ket.Shard.Events do
  @moduledoc """
  The owner half of hooked-event dispatch (03 §6.3), run serialized at the user's partition by
  `Ket.Shard.dispatch_events/4`. Per entry `{uuid, name, lane_job, spawn_job}`, in order:

    a. a uuid in the user's recent set (or earlier in the same call) is a duplicate: no counter, no job;
    b. the counter `"e:" <> name` (`counter/1`) is incremented: the value is `ctx.userTriggerCount`;
    c. the jobs get the post-increment value as their first argument: `{m, f, a}` becomes `{m, f, [count | a]}`,
       the lane job as `{:lane, …}` (the user's ordered lane), the spawn job as `{:spawn, …}` (`Ket.Shard.Partition`).

  The recent set has two parts, both `uuid => seen_at_ms`. The volatile `:w` (memory only) holds up to 4,096 uuids
  of the last 24 h (the oldest pruned in batches of 512, so a hot user does not sort on every event). The persisted
  `:u` holds only the last 10 minutes, at most 256 (pruned by age on every write), which covers SDK retries, WAL
  replays and handoffs while keeping the row a few KB: it is rewritten on every hooked event. The partition starts
  the jobs only after that state is committed, so a replayed or retried batch is recognised after a handoff or a
  restart of the owner too (within the persisted window).

  Counters absorbed by `Ket.Shard.State.absorb/2` for names the user had no counter of wait in `:s`
  (`counter => n`) and are added to the seed when the counter is created, so the stored history still counts.

  Counter bootstrap: with `seed: :ask` an entry whose counter does not exist yet makes the call answer
  `{:seed, names}` and change nothing; the caller asks its count source and calls again with `seed: %{name => n}`
  (a counter created meanwhile keeps its value). `seed: :skip` starts missing counters at 0.
  """

  @max_seen 4_096
  @prune_slack 512
  @seen_ms 86_400_000
  @keep 256
  @keep_slack 64
  @keep_ms 600_000

  @typedoc "`uuid` 16 bytes; jobs `{m, f, a}` or nil."
  @type entry :: {binary(), String.t(), mfa() | nil, mfa() | nil}

  @doc "The shard counter of event `name` (the per-user trigger count)."
  @spec counter(String.t()) :: String.t()
  def counter(name), do: "e:" <> name

  @doc false
  def dispatch(state, entries, now, seed) do
    recent = Map.get(state, :u, %{})
    seen = Map.get(state, :w, %{})
    counters = Map.get(state, :c, %{})
    pending = Map.get(state, :s, %{})
    {fresh, dups} = split(entries, recent, seen)

    missing =
      for {_, name, _, _} <- fresh,
          not is_map_key(counters, counter(name)),
          uniq: true,
          do: name

    if seed == :ask and missing != [] do
      {{:seed, missing}, state}
    else
      counters =
        Enum.reduce(missing, counters, fn name, c ->
          Map.put(c, counter(name), base(seed, name) + Map.get(pending, counter(name), 0))
        end)

      pending = Map.drop(pending, Enum.map(missing, &counter/1))
      {counters, accepted, jobs} = count(fresh, counters)
      seen = fresh |> add(seen, now) |> prune(now)
      recent = fresh |> add(recent, now) |> keep(now)

      state =
        state
        |> Map.merge(%{c: counters, u: recent, w: seen})
        |> then(&if(pending == %{}, do: Map.delete(&1, :s), else: Map.put(&1, :s, pending)))

      {{:ok, %{accepted: accepted, duplicate: dups}}, state, jobs}
    end
  end

  defp add(fresh, set, now),
    do: Enum.reduce(fresh, set, fn {u, _, _, _}, acc -> Map.put(acc, u, now) end)

  # fresh entries in order, and the uuids of duplicates (seen before, or twice in this call)
  defp split(entries, recent, seen) do
    {fresh, dups, _} =
      Enum.reduce(entries, {[], [], seen}, fn {u, _, _, _} = e, {fresh, dups, seen} ->
        if is_map_key(seen, u) or is_map_key(recent, u),
          do: {fresh, [u | dups], seen},
          else: {[e | fresh], dups, Map.put(seen, u, true)}
      end)

    {Enum.reverse(fresh), Enum.reverse(dups)}
  end

  defp base(seed, name) when is_map(seed) do
    case seed do
      %{^name => n} when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp base(_seed, _name), do: 0

  defp count(fresh, counters) do
    {counters, accepted, jobs} =
      Enum.reduce(fresh, {counters, [], []}, fn {u, name, lane, spawn}, {c, acc, jobs} ->
        n = Map.get(c, counter(name), 0) + 1
        jobs = job(:spawn, spawn, n, job(:lane, lane, n, jobs))
        {Map.put(c, counter(name), n), [{u, n} | acc], jobs}
      end)

    {counters, Enum.reverse(accepted), Enum.reverse(jobs)}
  end

  defp job(_kind, nil, _n, jobs), do: jobs
  defp job(kind, {m, f, a}, n, jobs), do: [{kind, {m, f, [n | a]}} | jobs]

  defp prune(seen, _now) when map_size(seen) <= @max_seen + @prune_slack do
    seen
  end

  defp prune(seen, now) do
    seen
    |> Enum.reject(fn {_, at} -> now - at > @seen_ms end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(@max_seen)
    |> Map.new()
  end

  # the persisted window: by age on every write, by count in batches of @keep_slack
  defp keep(recent, now) do
    recent = Map.reject(recent, fn {_, at} -> now - at > @keep_ms end)

    if map_size(recent) <= @keep + @keep_slack,
      do: recent,
      else: recent |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(@keep) |> Map.new()
  end
end
