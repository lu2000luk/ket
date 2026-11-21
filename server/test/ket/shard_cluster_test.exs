defmodule Ket.ShardClusterTest do
  # Multi-node handoff with `:peer`. Peers are driven over stdio and never connected to this node, so this node's own
  # shard stays out of their ring. Peer `a` hosts the shared in-memory store (Ket.ShardPeer.Store) and never leaves.
  # Sync points: membership converged on every live peer, then the workers made N more acknowledged steps.
  use ExUnit.Case, async: false

  @moduletag timeout: 180_000

  @workers 4
  @steps 150

  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  defp peer(tag) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"shard_#{tag}_#{System.unique_integer([:positive])}"
    {:ok, pid, node} = :peer.start(%{name: name, args: paths, connection: :standard_io})

    on_exit(fn ->
      try do
        :peer.stop(pid)
      catch
        _, _ -> :ok
      end
    end)

    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:elixir])
    {pid, node}
  end

  defp p({pid, _}, m, f, a \\ []), do: :peer.call(pid, m, f, a, 60_000)

  # the first member, hosting the store
  defp host do
    peer = peer(:a)
    :ok = p(peer, Ket.ShardPeer, :boot, [elem(peer, 1)])
    peer
  end

  # a new member using the store on `host`
  defp join(tag, {_, host_node}) do
    peer = peer(tag)
    :ok = p(peer, Ket.ShardPeer, :boot, [host_node])
    true = p(peer, Node, :connect, [host_node])
    peer
  end

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 15_000) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(10) && eventually(fun, stop)
    end
  end

  defp converge(peers) do
    nodes = peers |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    eventually(fn -> Enum.all?(peers, &(p(&1, Ket.ShardPeer, :members) == nodes)) end)
  end

  defp progress(loaders), do: loaders |> Enum.map(&p(&1, Ket.ShardPeer, :progress)) |> Enum.sum()

  defp advance(loaders) do
    base = progress(loaders)
    eventually(fn -> progress(loaders) >= base + @steps end)
  end

  defp keys do
    env = Ket.ID.generate("env")
    for i <- 1..16, do: {env, "usr_#{i}"}
  end

  defp stop_load(loaders) do
    loaders
    |> Enum.map(&p(&1, Ket.ShardPeer, :stop_load))
    |> Enum.reduce(
      %{},
      &Map.merge(&1, &2, fn _, x, y -> Map.merge(x, y, fn _, m, n -> m + n end) end)
    )
  end

  # every acknowledged increment and CAS is in the final state, once
  defp assert_exact(reader, keys, acked) do
    for key <- keys do
      %{incr: incr, cas: cas} = Map.fetch!(acked, key)
      assert p(reader, Ket.Shard, :count, [key, "n"]) == {:ok, incr}
      assert p(reader, Ket.Shard, :get, [key, "c"]) == {:ok, {cas, cas}}
    end
  end

  # every live member agrees on each key's owner, and only the owner holds it
  defp assert_owned(peers, keys) do
    for key <- keys do
      [owner] = peers |> Enum.map(&p(&1, Ket.Shard, :owner, [key])) |> Enum.uniq()

      eventually(fn ->
        Enum.all?(peers, &(p(&1, Ket.ShardPeer, :held?, [key]) == (elem(&1, 1) == owner)))
      end)
    end
  end

  test "a node joining and a node leaving gracefully lose no increment and apply none twice" do
    a = host()
    b = join(:b, a)
    c = join(:c, a)
    converge([a, b, c])
    keys = keys()
    # b leaves later, so it carries no load
    loaders = [a, c]
    for l <- loaders, do: :ok = p(l, Ket.ShardPeer, :start_load, [keys, @workers, []])
    advance(loaders)

    d = join(:d, a)
    converge([a, b, c, d])
    advance(loaders)

    :ok = p(b, Ket.ShardPeer, :stop_shard)
    converge([a, c, d])
    advance(loaders)

    acked = stop_load(loaders)
    assert Enum.all?(acked, fn {_, %{errors: e}} -> e == 0 end), inspect(acked)
    assert_exact(d, keys, acked)
    assert_owned([a, c, d], keys)
    assert Enum.all?(keys, &(p(b, Ket.ShardPeer, :held?, [&1]) == false))
  end

  test "an abrupt node loss and a join under durable idem writes lose no increment and apply none twice" do
    a = host()
    b = join(:b, a)
    c = join(:c, a)
    converge([a, b, c])
    keys = keys()
    loaders = [a, b]

    for l <- loaders,
        do: :ok = p(l, Ket.ShardPeer, :start_load, [keys, @workers, [idem: true, durable: true]])

    advance(loaders)

    # c dies with whatever it held in memory and whatever replies were in flight
    :peer.cast(elem(c, 0), :erlang, :halt, [])
    converge([a, b])
    advance(loaders)

    d = join(:d, a)
    converge([a, b, d])
    advance(loaders)

    acked = stop_load(loaders)
    assert_exact(a, keys, acked)
    assert_owned([a, b, d], keys)
  end
end
