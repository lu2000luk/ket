defmodule Ket.RailwayPeer do
  @moduledoc false
  # test-only code: unchecked boundary. Runs on `:peer` nodes of Ket.Cluster.RailwayClusterTest: the strategy's
  # injected resolver, heartbeats and address -> node mapping read what the test put in this node's persistent_term.
  use Boundary, check: [in: false, out: false]

  @doc "Starts libcluster with the railway strategy, unlinked so it outlives the `:peer.call` process."
  def start(interval) do
    {:ok, _} = Application.ensure_all_started(:libcluster)

    config = [
      query: "ket.railway.internal",
      node_basename: "ket",
      polling_interval: interval,
      jitter: 0,
      resolver: &__MODULE__.resolve/1,
      heartbeats: &__MODULE__.heartbeats/1,
      to_node: &__MODULE__.to_node/1
    ]

    {:ok, sup} =
      Cluster.Supervisor.start_link([[ket: [strategy: Ket.Cluster.Railway, config: config]]])

    Process.unlink(sup)
    :ok
  end

  @doc """
  Sets this node's DNS answers (a list of address lists, served in turn: one answer is a steady DNS, several a
  flapping one), heartbeat nodes and address book (`%{address => node}`). Returns the number of lookups so far.
  """
  def set(answers, beats, book) do
    :persistent_term.put({__MODULE__, :dns}, List.to_tuple(answers))
    :persistent_term.put({__MODULE__, :beats}, beats)
    :persistent_term.put({__MODULE__, :book}, book)
    lookups()
  end

  @doc "Lookups made by the strategy on this node."
  def lookups, do: :counters.get(counter(), 1)

  def resolve(_domain) do
    answers = :persistent_term.get({__MODULE__, :dns}, {[]})
    n = lookups()
    :counters.add(counter(), 1, 1)
    elem(answers, rem(n, tuple_size(answers)))
  end

  defp counter do
    case :persistent_term.get({__MODULE__, :counter}, nil) do
      nil ->
        c = :counters.new(1, [])
        :persistent_term.put({__MODULE__, :counter}, c)
        c

      c ->
        c
    end
  end

  def heartbeats(_basename), do: :persistent_term.get({__MODULE__, :beats}, [])
  def to_node(ip), do: Map.fetch!(:persistent_term.get({__MODULE__, :book}, %{}), ip)

  @doc "Publishes `info` in the node info `:pg` group of this node (27 §15), unlinked like `start/1`."
  def node_info(info) do
    case :pg.start(Ket.Cluster) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    {:ok, _} = GenServer.start(Ket.Cluster.NodeInfo, info, name: Ket.Cluster.NodeInfo)
    :ok
  end

  @doc "The other nodes this node is connected to, sorted (visible ones only)."
  def peers, do: Enum.sort(Node.list())
end
