defmodule Ket.Cluster.RailwayClusterTest do
  # 27 §12.2 (#569): three `:peer` nodes form, heal and shrink a cluster through Ket.Cluster.Railway with an injected
  # resolver (partial and flapping answers) and heartbeat-only peers. Peers are driven over stdio and never connected
  # to this node; fake private addresses map to the peers' real node names (`Ket.RailwayPeer`).
  use ExUnit.Case, async: false

  @moduletag timeout: 120_000
  @interval 50

  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  defp peer(tag, extra \\ %{}) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"rw_#{tag}_#{System.unique_integer([:positive])}"

    {:ok, pid, node} =
      :peer.start(
        Map.merge(%{name: name, args: paths, connection: :standard_io}, extra, fn :args, a, b ->
          a ++ b
        end)
      )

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

  defp p({pid, _}, m, f, a \\ []), do: :peer.call(pid, m, f, a, 30_000)

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 20_000) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(20) && eventually(fun, stop)
    end
  end

  defp sees?(peer, nodes), do: p(peer, Ket.RailwayPeer, :peers) == Enum.sort(nodes)

  defp formed?(peers) do
    nodes = Enum.map(peers, &elem(&1, 1))
    Enum.all?(peers, fn {_, n} = x -> sees?(x, nodes -- [n]) end)
  end

  # the strategy on `peer` made `n` more lookups (polls) since `from`
  defp polls(peer, from, n),
    do: eventually(fn -> p(peer, Ket.RailwayPeer, :lookups) >= from + n end)

  test "partial answers and a heartbeat-only peer form the cluster; it heals, survives flapping and shrinks" do
    [a, b, c] = peers = for t <- [:a, :b, :c], do: peer(t)
    [na, nb, nc] = Enum.map(peers, &elem(&1, 1))
    [ia, ib, ic] = ips = for i <- 1..3, do: {10, 250, 0, i}
    book = Map.new(Enum.zip(ips, [na, nb, nc]))

    # partial answers: a's DNS lists b only, b's lists a only; c is in nobody's DNS and its own is empty, it finds a
    # through the heartbeats alone
    p(a, Ket.RailwayPeer, :set, [[[ib]], [], book])
    p(b, Ket.RailwayPeer, :set, [[[ia]], [], book])
    p(c, Ket.RailwayPeer, :set, [[[]], [na], book])
    for x <- peers, do: :ok = p(x, Ket.RailwayPeer, :start, [@interval])

    eventually(fn -> formed?(peers) end)
    snap = p(c, Ket.Cluster.Railway, :snapshot)
    assert [%{node: ^na, via: ["heartbeat"], error: nil}] = snap.peers
    assert is_integer(snap.polled_at)

    # heal: a drops b; b is still in a's answer, so a's next polls connect it again
    true = p(a, Node, :disconnect, [nb])
    eventually(fn -> formed?(peers) end)

    # flapping: a's answers alternate between everyone, nobody and itself; no node is missing three polls in a row,
    # so nobody is dropped
    p(b, Ket.RailwayPeer, :set, [[[ia, ic]], [], book])
    p(c, Ket.RailwayPeer, :set, [[[ia, ib]], [], book])
    from = p(a, Ket.RailwayPeer, :set, [[[ia, ib, ic], [], [ia]], [], book])
    polls(a, from, 9)
    assert formed?(peers)
    assert Enum.all?(p(a, Ket.Cluster.Railway, :snapshot).peers, &(&1.via != []))

    # shrink: c goes away and leaves the answers; a and b stay together and forget c after three missed polls
    :peer.stop(elem(c, 0))
    from = p(a, Ket.RailwayPeer, :set, [[[ia, ib]], [], book])
    p(b, Ket.RailwayPeer, :set, [[[ia, ib]], [], book])
    eventually(fn -> sees?(a, [nb]) and sees?(b, [na]) end)
    polls(a, from, 4)
    assert [%{node: ^nb}] = p(a, Ket.Cluster.Railway, :snapshot).peers
  end

  @tag :ipv6
  test "IPv6: nodes named after an IPv6 address cluster over inet6_tcp from AAAA answers" do
    v6 = %{host: ~c"::1", longnames: true, args: [~c"-proto_dist", ~c"inet6_tcp"]}
    [a, b] = peers = for t <- [:a6, :b6], do: peer(t, v6)
    [na, nb] = Enum.map(peers, &elem(&1, 1))
    assert to_string(na) =~ "@::1"

    # a's answer has an IPv4 address too: a keeps the AAAA one (its own family)
    loop6 = {0, 0, 0, 0, 0, 0, 0, 1}
    p(a, Ket.RailwayPeer, :set, [[[{10, 250, 0, 9}, loop6]], [], %{loop6 => nb}])
    p(b, Ket.RailwayPeer, :set, [[[]], [], %{}])
    for x <- peers, do: :ok = p(x, Ket.RailwayPeer, :start, [@interval])

    eventually(fn -> sees?(a, [nb]) and sees?(b, [na]) end)
  end
end
