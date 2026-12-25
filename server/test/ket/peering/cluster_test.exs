defmodule Ket.Peering.ClusterTest do
  # 21 §8.1: an edit or a revoke of a share applies on every node within a second. Two peer nodes run only PubSub
  # and the key cache (`Ket.PeerBoot`), as in `Ket.KeysClusterTest`.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Tenancy}
  alias Ket.Peering.Shares

  setup_all do
    unless Node.alive?() do
      System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"ket_test_#{System.unique_integer([:positive])}", :shortnames)
    end

    :ok
  end

  defp start_peer(i) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"ket_share#{i}_#{System.unique_integer([:positive])}"
    {:ok, pid, node} = :peer.start_link(%{name: name, args: paths, connection: :standard_io})
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:elixir])
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:phoenix_pubsub])
    :ok = :peer.call(pid, Ket.PeerBoot, :start, [])
    :erpc.call(node, Node, :connect, [node()])
    pid
  end

  defp eventually(fun, ms), do: poll(fun, System.monotonic_time(:millisecond) + ms)

  defp poll(fun, stop) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > stop -> false
      true -> Process.sleep(5) && poll(fun, stop)
    end
  end

  test "an edit and a revoke reach two nodes within a second" do
    peers = for i <- 1..2, do: start_peer(i)
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, _} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, share, token} = Shares.create(org.id, %{name: "s", data_kinds: ["flags"]}, nil)

    on_peers = fn ->
      for pid <- peers, do: :peer.call(pid, Keys, :authenticate, [token, "rest"])
    end

    kinds = fn -> for {:ok, a} <- on_peers.(), do: a.share.data_kinds end

    # pg scopes need a moment to see each other
    assert eventually(
             fn ->
               Keys.share_changed(share.id)
               kinds.() == [["flags"], ["flags"]]
             end,
             5_000
           )

    {:ok, share, _} = Shares.update(share, %{data_kinds: ["flags", "events"]}, nil)
    assert eventually(fn -> kinds.() == [["flags", "events"], ["flags", "events"]] end, 1_000)

    {:ok, _} = Shares.revoke(share, nil)
    assert eventually(fn -> Enum.all?(on_peers.(), &(&1 == :error)) end, 1_000)
    assert Keys.authenticate(token, "rest") == :error
  end
end
