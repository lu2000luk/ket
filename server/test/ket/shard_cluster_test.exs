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

  # every acknowledged increment and CAS is in the final state, once; a write that errored with "may have applied" is
  # in it at most once (so with none of those, the count is exact)
  defp assert_exact(reader, keys, acked) do
    for key <- keys do
      %{incr: incr, cas: cas, maybe_incr: mi, maybe_cas: mc} = Map.fetch!(acked, key)
      assert {:ok, n} = p(reader, Ket.Shard, :count, [key, "n"])
      assert n in incr..(incr + mi)
      assert {:ok, {c, version}} = p(reader, Ket.Shard, :get, [key, "c"]) |> normalize()
      assert c == version and c in cas..(cas + mc)
    end
  end

  # a key never written reads as nil
  defp normalize({:ok, nil}), do: {:ok, {0, 0}}
  defp normalize(other), do: other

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

    # a stopping node may lose a call it had queued: such a write may be reported as unconfirmed, never applied twice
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

  test "an abrupt node loss under durable writes without idem keys applies nothing twice and loses no acknowledged write" do
    a = host()
    b = join(:b, a)
    c = join(:c, a)
    converge([a, b, c])
    keys = keys()
    loaders = [a, b]

    for l <- loaders,
        do: :ok = p(l, Ket.ShardPeer, :start_load, [keys, @workers, [durable: true]])

    advance(loaders)
    :peer.cast(elem(c, 0), :erlang, :halt, [])
    converge([a, b])
    advance(loaders)

    acked = stop_load(loaders)

    # the calls caught by the crash are unconfirmed ("may have applied"); every other error certainly did not apply
    assert Enum.sum(for {_, %{incr: n}} <- acked, do: n) > 0
    assert_exact(a, keys, acked)
  end

  # the acknowledged `{uuid, key}` of every loader, newest first
  defp stop_events(loaders) do
    loaders
    |> Enum.flat_map(&p(&1, Ket.ShardPeer, :stop_load))
    |> Enum.sort_by(&elem(&1, 2), :desc)
    |> Enum.map(fn {u, key, _} -> {u, key} end)
  end

  # the newest `n` acknowledged events of each user: across handoffs dedupe holds only within the persisted
  # window (`Ket.Shard.Events`, the last 256 per user), so a replay past it legitimately runs old events again
  defp newest(acked, n),
    do: acked |> Enum.group_by(&elem(&1, 1)) |> Enum.flat_map(fn {_, l} -> Enum.take(l, n) end)

  # replays every acknowledged hooked event at `peer` (one call per user): returns the uuids accepted again
  defp replay(peer, acked),
    do: p(peer, Ket.ShardPeer, :replay, [Enum.group_by(acked, &elem(&1, 1), &elem(&1, 0))])

  test "hooked events dispatched twice, across a join and a graceful leave, then replayed, run once each" do
    a = host()
    b = join(:b, a)
    c = join(:c, a)
    converge([a, b, c])
    keys = keys()
    loaders = [a, c]
    for l <- loaders, do: :ok = p(l, Ket.ShardPeer, :start_load, [keys, @workers, [events: true]])
    advance(loaders)

    d = join(:d, a)
    converge([a, b, c, d])
    advance(loaders)

    :ok = p(b, Ket.ShardPeer, :stop_shard)
    converge([a, c, d])
    advance(loaders)

    acked = stop_events(loaders)
    assert acked != []

    # a replay at another node (the WAL consumer after a restart, a retried batch) within the window is all duplicates
    assert replay(d, newest(acked, 200)) == []

    # spawn jobs start after the commit (a draining owner starts those it accepted), so every event ran once
    eventually(fn -> map_size(p(a, Ket.ShardPeer, :hook_runs)) == length(acked) end)
    runs = p(a, Ket.ShardPeer, :hook_runs)
    assert Enum.all?(acked, fn {u, _} -> runs[u] == 1 end)

    for {{env, user} = key, n} <- Enum.frequencies_by(acked, &elem(&1, 1)),
        do: assert(p(d, Ket.Shard, :trigger_count, [env, user, "ev"]) == {:ok, n}, inspect(key))
  end

  test "hooked events under an abrupt node loss and a replay never run twice" do
    a = host()
    b = join(:b, a)
    c = join(:c, a)
    converge([a, b, c])
    keys = keys()
    loaders = [a, b]
    for l <- loaders, do: :ok = p(l, Ket.ShardPeer, :start_load, [keys, @workers, [events: true]])
    advance(loaders)

    :peer.cast(elem(c, 0), :erlang, :halt, [])
    converge([a, b])
    advance(loaders)

    acked = stop_events(loaders)

    # events c accepted but had not committed are lost with it: the replay runs them now, for the first time
    again = replay(a, acked)
    # and a second replay finds every event recorded
    assert replay(b, acked) == []

    # once the replay's own runs are in, nothing ran twice
    eventually(fn ->
      runs = p(a, Ket.ShardPeer, :hook_runs)
      Enum.all?(again, &Map.has_key?(runs, &1))
    end)

    runs = p(a, Ket.ShardPeer, :hook_runs)
    assert map_size(runs) > 0

    assert Enum.all?(runs, fn {_, n} -> n == 1 end),
           inspect(Enum.filter(runs, &(elem(&1, 1) > 1)))
  end

  test "a key the store keeps refusing is dropped with an error and does not hold other keys back" do
    a = host()
    converge([a])
    env = Ket.ID.generate("env")
    {good, bad} = {{env, "usr_good"}, {env, "poison"}}

    task = Task.async(fn -> p(a, Ket.Shard, :incr, [bad, "n", 1, [durable: true]]) end)
    assert p(a, Ket.Shard, :incr, [good, "n", 1, [durable: true]]) == {:ok, 1}

    assert {:error, %Ket.Error{code: :unavailable}} = Task.await(task, 30_000)
    # the refused write is gone: the key reloads the stored (empty) state
    assert p(a, Ket.Shard, :count, [bad, "n"]) == {:ok, 0}
    assert p(a, Ket.Shard, :count, [good, "n"]) == {:ok, 1}
  end
end
