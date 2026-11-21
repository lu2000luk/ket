defmodule Ket.Shard.Member do
  @moduledoc false
  # This node's membership in the `state` group. Started after the partitions, so traffic arrives once they run;
  # stopped first: it leaves the group, then drains every partition, so new owners load committed state at once.
  # It also remembers which nodes left the group lately: such a node may still be draining, so a new owner must ask it
  # to release keys (`recently_left/0`) although the group no longer lists it.
  use GenServer

  @left :ket_shard_left
  @left_ms 30_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def child_spec(arg), do: Map.put(super(arg), :shutdown, 10_000)

  @doc "Connected nodes that left the `state` group within the last 30 s."
  def recently_left do
    cutoff = System.monotonic_time(:millisecond) - @left_ms
    connected = Node.list()

    for {node, at} <- :ets.tab2list(@left), at > cutoff, node in connected, do: node
  rescue
    ArgumentError -> []
  end

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(@left, [:named_table, :public, :set])
    {ref, _} = Ket.Cluster.monitor(:state)
    :ok = Ket.Cluster.join(:state)
    Ket.Shard.ring_changed()
    {:ok, ref}
  end

  @impl true
  def handle_info({ref, event, _, pids}, ref) do
    if event == :leave do
      at = System.monotonic_time(:millisecond)
      for node <- pids |> Enum.map(&node/1) |> Enum.uniq(), do: :ets.insert(@left, {node, at})
    end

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
