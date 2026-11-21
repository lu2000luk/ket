defmodule Ket.Shard.Member do
  @moduledoc false
  # This node's membership in the `state` group. Started after the partitions, so traffic arrives once they run;
  # stopped first: it leaves the group, then drains every partition, so new owners load committed state at once.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def child_spec(arg), do: Map.put(super(arg), :shutdown, 10_000)

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {ref, _} = Ket.Cluster.monitor(:state)
    :ok = Ket.Cluster.join(:state)
    Ket.Shard.ring_changed()
    {:ok, ref}
  end

  @impl true
  def handle_info({ref, _, _, _}, ref) do
    Ket.Shard.ring_changed()
    {:noreply, ref}
  end

  def handle_info(_, ref), do: {:noreply, ref}

  @impl true
  def terminate(_, _) do
    Ket.Cluster.leave(:state)
    Ket.Shard.ring_changed()
    Ket.Shard.flush()
  end
end
