defmodule Ket.Docs.ClusterTest do
  # 30 §14.3, §17 (#611): activating a docs bundle swaps the local tree on every node, and `bundled` rolls every
  # node back. The peer runs PubSub and its own docs store over the shared object store, with its own data dir (no
  # DB), so it extracts the bundle itself. Node-global state: not async.
  use Ket.RepoCase, async: false

  alias Ket.Docs.{Bundle, Bundles, Store}
  alias Ket.DocsFixture, as: Fx

  @moduletag :tmp_dir

  setup_all do
    unless Node.alive?() do
      System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"ket_test_#{System.unique_integer([:positive])}", :shortnames)
    end

    :ok
  end

  setup %{tmp_dir: tmp} do
    docs = Application.get_env(:ket, Ket.Docs)
    storage = Application.get_env(:ket, Ket.Storage)
    File.mkdir_p!(Path.join(tmp, "bundled"))
    File.write!(Path.join(tmp, "bundled/README.md"), "# Bundled\n")

    Application.put_env(:ket, Ket.Docs,
      root: Path.join(tmp, "bundled"),
      data_dir: Path.join(tmp, "a")
    )

    Application.put_env(:ket, Ket.Storage, root: Path.join(tmp, "objects"))
    {:ok, _} = Store.swap(nil)

    on_exit(fn ->
      Store.swap(nil)

      if docs,
        do: Application.put_env(:ket, Ket.Docs, docs),
        else: Application.delete_env(:ket, Ket.Docs)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
    end)

    :ok
  end

  defp start_peer(tmp) do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"ket_docs_peer_#{System.unique_integer([:positive])}"
    {:ok, pid, node} = :peer.start_link(%{name: name, args: paths, connection: :standard_io})
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:elixir])
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:phoenix_pubsub])

    :ok =
      :peer.call(pid, :application, :set_env, [
        :ket,
        Ket.Docs,
        [root: Path.join(tmp, "bundled"), data_dir: Path.join(tmp, "b")]
      ])

    :ok =
      :peer.call(pid, :application, :set_env, [
        :ket,
        Ket.Storage,
        [root: Path.join(tmp, "objects")]
      ])

    :ok = :peer.call(pid, Ket.PeerBoot, :start, [])
    {:ok, store} = :peer.call(pid, GenServer, :start, [Store, [load: false], [name: Store]])
    true = :erpc.call(node, Node, :connect, [node()])
    {pid, node, store}
  end

  # pg membership may take a moment to reach the peer: re-send the activation until it took effect there
  defp await_peer(peer, bundle, check) do
    Enum.reduce_while(1..250, nil, fn _, _ ->
      Store.broadcast(bundle)
      got = :erpc.call(peer, Store, :active, [])
      if check.(got), do: {:halt, got}, else: wait(got)
    end)
  end

  defp wait(got) do
    Process.sleep(20)
    {:cont, got}
  end

  test "activation swaps the tree on both nodes; bundled rolls both back", %{tmp_dir: tmp} do
    gz = Fx.tar_gz(Fx.good_entries())
    sha = Bundles.sha256(gz)
    {:ok, _} = Ket.Storage.put(Bundle.object_key(sha), gz)

    b =
      Repo.insert!(%Bundle{
        version: Bundles.line(),
        commit: "c1",
        sha256: sha,
        bytes: byte_size(gz),
        file_count: 4,
        source_url: "http://fake/b",
        status: :ready
      })

    {_pid, peer, _store} = start_peer(tmp)

    assert {:ok, %{active: %Bundle{}}} = Bundles.activate(b.id, "member:m")
    assert Ket.Docs.root() == Path.join([tmp, "a", "docs", sha])

    remote = await_peer(peer, Repo.get!(Bundle, b.id), &match?(%{sha256: ^sha}, &1))
    assert %{root: root, id: id} = remote
    assert id == b.id and root == Path.join([tmp, "b", "docs", sha])
    assert {:ok, "# Quickstart" <> _} = :erpc.call(peer, Ket.Docs, :read, ["guides/quick.md"])
    assert %{bundle_id: ^id, error: nil} = :erpc.call(peer, Store, :node_status, [])
    assert [_, _] = Store.cluster_status()

    assert {:ok, %{active: nil}} = Bundles.activate("bundled", nil)
    assert Ket.Docs.root() == Path.join(tmp, "bundled")
    assert await_peer(peer, nil, &is_nil/1) == nil
    assert {:ok, "# Bundled" <> _} = :erpc.call(peer, Ket.Docs, :read, ["README.md"])
  end
end
