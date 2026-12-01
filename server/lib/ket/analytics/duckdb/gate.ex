defmodule Ket.Analytics.DuckDB.Gate do
  @moduledoc """
  Bounds the concurrent DuckDB reads of one owner (11 §7.2: 4 read connections), so heavy reads cannot take every
  dirty CPU scheduler from the writer. A read waits in FIFO order for a slot and holds it until it releases or its
  process ends. A caller that times out cancels a read still waiting (it never runs); a read already running keeps
  its slot until its statement returns (duckdbex has no interrupt), so an abandoned statement still counts.
  """
  use GenServer

  @spec start_link(pos_integer) :: GenServer.on_start()
  def start_link(max), do: GenServer.start_link(__MODULE__, max)

  @doc "Waits for a slot: `{:ok, slot}`, or `:cancelled` when `cancel/2` dropped the waiting caller."
  @spec acquire(pid) :: {:ok, reference} | :cancelled
  def acquire(gate), do: GenServer.call(gate, :acquire, :infinity)

  @doc "Gives `slot` back."
  @spec release(pid, reference) :: :ok
  def release(gate, slot), do: GenServer.cast(gate, {:release, slot})

  @doc "Drops `pid` from the queue if it is still waiting (a running read is left to finish)."
  @spec cancel(pid, pid) :: :ok
  def cancel(gate, pid), do: GenServer.cast(gate, {:cancel, pid})

  @impl true
  def init(max), do: {:ok, %{max: max, held: MapSet.new(), waiting: :queue.new()}}

  @impl true
  def handle_call(:acquire, {pid, _} = from, s) do
    slot = Process.monitor(pid)

    if MapSet.size(s.held) < s.max,
      do: {:reply, {:ok, slot}, %{s | held: MapSet.put(s.held, slot)}},
      else: {:noreply, %{s | waiting: :queue.in({slot, pid, from}, s.waiting)}}
  end

  @impl true
  def handle_cast({:release, slot}, s) do
    Process.demonitor(slot, [:flush])
    {:noreply, drop(s, slot)}
  end

  def handle_cast({:cancel, pid}, s) do
    {gone, waiting} = s.waiting |> :queue.to_list() |> Enum.split_with(&(elem(&1, 1) == pid))

    for {slot, _, from} <- gone do
      Process.demonitor(slot, [:flush])
      GenServer.reply(from, :cancelled)
    end

    {:noreply, %{s | waiting: :queue.from_list(waiting)}}
  end

  @impl true
  def handle_info({:DOWN, slot, :process, _, _}, s), do: {:noreply, drop(s, slot)}

  defp drop(s, slot) do
    if MapSet.member?(s.held, slot),
      do: grant(%{s | held: MapSet.delete(s.held, slot)}),
      else: %{s | waiting: :queue.filter(&(elem(&1, 0) != slot), s.waiting)}
  end

  defp grant(s) do
    case :queue.out(s.waiting) do
      {{:value, {slot, _, from}}, waiting} ->
        GenServer.reply(from, {:ok, slot})
        %{s | held: MapSet.put(s.held, slot), waiting: waiting}

      {:empty, _} ->
        s
    end
  end
end
