defmodule Ket.Cluster.NodeInfoClusterTest do
  # 27 §15 (#572): three `:peer` nodes publish their replica facts in the node info `:pg` group; any node maps every
  # node to its Railway replica from one ETS read (no Railway API: no fake is running), adoption matches each node
  # to its replica monitor, and a span recorded for another node's request carries this node's replica and region.
  # Peers are driven over stdio and never connected to this node (as in Ket.Cluster.RailwayClusterTest).
  use ExUnit.Case, async: false

  alias Ket.Krm.Monitor
  alias Ket.Railway.Monitors

  @moduletag timeout: 120_000

  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  defp peer(tag) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"ni_#{tag}_#{System.unique_integer([:positive])}"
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

  defp p({pid, _}, m, f, a), do: :peer.call(pid, m, f, a, 30_000)

  defp eventually(fun, stop \\ System.monotonic_time(:millisecond) + 20_000) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> flunk("condition not met in time")
      true -> Process.sleep(20) && eventually(fun, stop)
    end
  end

  defp info(replica, region, roles),
    do: %{
      replica_id: replica,
      region: region,
      deployment_id: "dep-1",
      roles: roles,
      hostname: "host-" <> replica,
      started_ms: 1_000
    }

  test "every node maps every node to its replica without an API call" do
    [a, b, c] = peers = for t <- [:a, :b, :c], do: peer(t)
    [na, nb, nc] = Enum.map(peers, &elem(&1, 1))

    infos = %{
      na => info("rep-a", "europe-west4-drams3a", ["edge", "api"]),
      nb => info("rep-b", "us-west2", ["query", "jobs"]),
      nc => info("rep-c", "us-west2", ["state"])
    }

    for {x, n} <- Enum.zip(peers, [na, nb, nc]),
        do: :ok = p(x, Ket.RailwayPeer, :node_info, [infos[n]])

    true = p(a, Node, :connect, [nb])
    true = p(a, Node, :connect, [nc])

    # each node, not only the one that connected, sees all three
    for x <- peers do
      eventually(fn -> map_size(p(x, Ket.Cluster.NodeInfo, :all, [])) == 3 end)
      assert p(x, Ket.Cluster.NodeInfo, :all, []) == infos
    end

    nodes = Monitors.from_infos(p(c, Ket.Cluster.NodeInfo, :all, []))

    assert Enum.map(nodes, &{&1.node, &1.replica_id}) ==
             Enum.sort([{na, "rep-a"}, {nb, "rep-b"}, {nc, "rep-c"}])

    # the poller's adoption: each node to its replica monitor, by replica id
    replicas =
      Map.new(["rep-a", "rep-b", "rep-c"], fn rid ->
        {rid, %Monitor{name: "rw.ket." <> rid, self: false, platform_ref: %{"replica_id" => rid}}}
      end)

    for n <- nodes do
      assert {rid, _} = Monitors.match(n, replicas)
      assert rid == n.replica_id
    end

    # a span b recorded for a request on a: b's node, replica and region; on a itself nothing is added
    owner = p(a, :erlang, :whereis, [Ket.Cluster.NodeInfo])
    spans = [%{attrs: %{"db.system.name" => "clickhouse"}}, %{count: 3}]

    assert [%{attrs: attrs}, %{count: 3}] = p(b, Ket.Trace, :on_node, [owner, spans])

    assert attrs == %{
             "db.system.name" => "clickhouse",
             "ket.node" => to_string(nb),
             "ket.replica_id" => "rep-b",
             "ket.replica_region" => "us-west2"
           }

    assert p(a, Ket.Trace, :on_node, [owner, spans]) == spans
  end
end
