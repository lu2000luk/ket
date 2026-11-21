defmodule Ket.Shard.Flusher do
  @moduledoc false
  # One per node: coalesces the partitions' dirty keys into one store write per batch (whatever arrived while the
  # previous write ran), replies to waiters `{from, msg, key}` after the commit, and retries with backoff while the
  # store is down, keeping everything pending.
  use GenServer
  require Logger

  alias Ket.Shard

  @backoff_ms 200

  def start_link(store), do: GenServer.start_link(__MODULE__, store, name: __MODULE__)

  def write(i, entries, waiting), do: GenServer.cast(__MODULE__, {:write, i, entries, waiting})

  def write_sync(i, entries, waiting, timeout),
    do: GenServer.call(__MODULE__, {:write, i, entries, waiting}, timeout)

  @doc false
  # returns once everything handed over before the call is committed
  def sync(timeout), do: GenServer.call(__MODULE__, :sync, timeout)

  @impl true
  def init(store) do
    Process.flag(:trap_exit, true)
    {:ok, %{store: store, pending: %{}, waiting: [], retry_at: nil}}
  end

  @impl true
  def handle_cast({:write, i, entries, waiting}, s), do: s |> add(i, entries, waiting) |> wait()

  @impl true
  def handle_call({:write, i, entries, waiting}, from, s),
    do: s |> add(i, entries, [{from, :ok, nil} | waiting]) |> wait()

  def handle_call(:sync, from, s), do: s |> add(0, [], [{from, :ok, nil}]) |> wait()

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

  # timeout 0: runs once the mailbox is empty, so concurrent hand-overs share one write
  defp wait(%{pending: p, waiting: []} = s) when map_size(p) == 0, do: {:noreply, s}
  defp wait(%{retry_at: nil} = s), do: {:noreply, s, 0}
  defp wait(s), do: {:noreply, s, max(0, s.retry_at - System.monotonic_time(:millisecond))}

  defp commit(%{pending: p} = s) when map_size(p) == 0, do: done(s, [])

  defp commit(s) do
    {mod, arg} = s.store
    entries = for {key, {_i, state, expect, new}} <- s.pending, do: {key, state, expect, new}

    case safe_write(mod, arg, entries) do
      {:ok, conflicts} ->
        for key <- conflicts do
          {i, _, _, _} = Map.fetch!(s.pending, key)
          Logger.warning("ket shard: stale write dropped (a newer owner wrote the key)")
          send(Shard.name(i), {:conflict, key})
        end

        done(s, conflicts)

      {:error, reason} ->
        Logger.warning("ket shard: store write failed, retrying: #{inspect(reason)}")
        %{s | retry_at: System.monotonic_time(:millisecond) + @backoff_ms}
    end
  end

  defp done(s, conflicts) do
    for {from, msg, key} <- s.waiting do
      GenServer.reply(from, if(key in conflicts, do: {:moved, nil}, else: msg))
    end

    %{s | pending: %{}, waiting: [], retry_at: nil}
  end

  defp safe_write(mod, arg, entries) do
    mod.write(arg, entries)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end
end
