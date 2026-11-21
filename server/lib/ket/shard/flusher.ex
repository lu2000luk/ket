defmodule Ket.Shard.Flusher do
  @moduledoc false
  # One per node: coalesces the partitions' dirty keys into one store write per batch (whatever arrived while the
  # previous write ran) and replies to waiters `{from, msg, key, deadline}` after the commit. While the store is down
  # everything stays pending and the retry backs off (200 ms doubling to 5 s). A batch that fails while the store
  # answers a probe is retried per key: a key that fails alone @max_attempts times is dropped (its waiters get an
  # error, its partition reloads the stored row), so one poison row cannot hold the rest back. Waiters whose callers
  # have given up (deadline passed) are discarded, so `waiting` stays bounded during an outage.
  use GenServer
  require Logger

  alias Ket.Shard

  @backoff_ms 200
  @backoff_cap_ms 5_000
  @max_attempts 5

  def start_link(store), do: GenServer.start_link(__MODULE__, store, name: __MODULE__)

  def write(i, entries, waiting), do: GenServer.cast(__MODULE__, {:write, i, entries, waiting})

  def write_sync(i, entries, waiting, timeout) do
    me = {nil, :ok, nil, deadline(timeout)}
    GenServer.call(__MODULE__, {:write, i, entries, waiting, me}, timeout)
  end

  @doc false
  # returns once everything handed over before the call is committed
  def sync(timeout),
    do:
      GenServer.call(__MODULE__, {:write, 0, [], [], {nil, :ok, nil, deadline(timeout)}}, timeout)

  @doc false
  # is the store failing right now (a shutdown drain then does not wait for it)
  def failing?, do: GenServer.call(__MODULE__, :failing?, 200)

  @doc false
  def deadline(ms), do: System.monotonic_time(:millisecond) + ms

  @impl true
  def init(store) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{store: store, pending: %{}, waiting: [], retry_at: nil, backoff: @backoff_ms, fails: %{}}}
  end

  @impl true
  def handle_cast({:write, i, entries, waiting}, s), do: s |> add(i, entries, waiting) |> wait()

  @impl true
  def handle_call({:write, i, entries, waiting, {_, msg, key, dl}}, from, s),
    do: s |> add(i, entries, [{from, msg, key, dl} | waiting]) |> wait()

  def handle_call(:failing?, _from, s), do: {:reply, s.retry_at != nil, s, timeout(s)}

  @impl true
  def handle_info(:timeout, s), do: s |> commit() |> wait()
  def handle_info(_, s), do: wait(s)

  @impl true
  def terminate(_, s), do: commit(s)

  # a later entry for a key keeps the first `expect` of the batch
  defp add(s, i, entries, waiting) do
    pending =
      Enum.reduce(entries, s.pending, fn {key, state, expect, new}, acc ->
        Map.update(acc, key, {i, state, expect, new}, fn {i, _, e, _} -> {i, state, e, new} end)
      end)

    %{s | pending: pending, waiting: waiting ++ s.waiting}
  end

  defp wait(s), do: {:noreply, s, timeout(s)}

  # 0: runs once the mailbox is empty, so concurrent hand-overs share one write
  defp timeout(%{pending: p, waiting: []}) when map_size(p) == 0, do: :infinity
  defp timeout(%{retry_at: nil}), do: 0
  defp timeout(s), do: max(0, s.retry_at - System.monotonic_time(:millisecond))

  defp commit(%{pending: p} = s) when map_size(p) == 0, do: finish(s, %{})

  defp commit(s) do
    case safe_write(s.store, entries(s.pending)) do
      {:ok, conflicts} ->
        out = Map.new(conflicts, &{&1, conflicted(s, &1)})
        finish(%{s | pending: %{}, fails: %{}}, out)

      {:error, reason} ->
        Logger.warning("ket shard: store write failed, retrying: #{inspect(reason)}")
        s |> isolate() |> then(fn {s, out} -> finish(s, out) end)
    end
  end

  defp entries(pending),
    do: for({key, {_i, state, expect, new}} <- pending, do: {key, state, expect, new})

  # the batch failed: if the store still answers (an empty write), find the keys it refuses, else it is down
  defp isolate(s) do
    case safe_write(s.store, []) do
      {:ok, _} -> Enum.reduce(s.pending, {s, %{}}, &write_one/2)
      {:error, _} -> {s, %{}}
    end
  end

  defp write_one({key, {_, state, expect, new}}, {s, out}) do
    case safe_write(s.store, [{key, state, expect, new}]) do
      {:ok, []} ->
        {forget(s, key), out}

      {:ok, [_]} ->
        {forget(s, key), Map.put(out, key, conflicted(s, key))}

      {:error, _} ->
        n = Map.get(s.fails, key, 0) + 1

        if n >= @max_attempts do
          Logger.error("ket shard: dropping a key the store refused #{n} times: #{inspect(key)}")
          {i, _, _, _} = Map.fetch!(s.pending, key)
          send(Shard.name(i), {:conflict, key})
          {forget(s, key), Map.put(out, key, :dropped)}
        else
          {%{s | fails: Map.put(s.fails, key, n)}, out}
        end
    end
  end

  defp forget(s, key),
    do: %{s | pending: Map.delete(s.pending, key), fails: Map.delete(s.fails, key)}

  defp conflicted(s, key) do
    {i, _, _, _} = Map.fetch!(s.pending, key)
    Logger.warning("ket shard: stale write dropped (a newer owner wrote the key)")
    send(Shard.name(i), {:conflict, key})
    :conflict
  end

  # answers the waiters whose key is settled (a nil key waits for everything), drops those past their deadline, and
  # schedules the retry of what is still pending
  defp finish(s, out) do
    now = System.monotonic_time(:millisecond)
    {done, open} = Enum.split_with(s.waiting, &settled?(&1, s.pending))

    for {from, msg, key, _} <- done, do: GenServer.reply(from, answer(Map.get(out, key), msg))

    s = %{s | waiting: Enum.reject(open, fn {_, _, _, dl} -> dl < now end)}

    if map_size(s.pending) == 0 do
      %{s | retry_at: nil, backoff: @backoff_ms}
    else
      %{s | retry_at: now + s.backoff, backoff: min(s.backoff * 2, @backoff_cap_ms)}
    end
  end

  defp settled?({_, _, nil, _}, pending), do: map_size(pending) == 0
  defp settled?({_, _, key, _}, pending), do: not is_map_key(pending, key)

  defp answer(:conflict, _), do: {:moved, nil}

  defp answer(:dropped, _),
    do:
      {:reply,
       {:error, Ket.Error.new(:unavailable, "the store refused this key; the write was dropped")}}

  defp answer(nil, msg), do: msg

  defp safe_write({mod, arg}, entries) do
    mod.write(arg, entries)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end
end
