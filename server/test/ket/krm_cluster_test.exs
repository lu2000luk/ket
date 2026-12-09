defmodule Ket.KrmClusterTest do
  # 26 §5.2: an agent long-polling one node wakes within a second of a config change saved on another node. The peer
  # runs only PubSub (no DB): the change is written here without a broadcast, and the peer sends the wake-up the
  # saving node would send after its commit.
  use Ket.RepoCase, async: false

  alias Ket.{Krm, Tenancy}
  alias Ket.Krm.{Config, ConfigVersion, Monitor}

  setup_all do
    unless Node.alive?() do
      System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"ket_test_#{System.unique_integer([:positive])}", :shortnames)
    end

    :ok
  end

  defp start_peer do
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    name = :"ket_krm_peer_#{System.unique_integer([:positive])}"
    {:ok, pid, node} = :peer.start_link(%{name: name, args: paths, connection: :standard_io})
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:elixir])
    {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:phoenix_pubsub])
    :ok = :peer.call(pid, Ket.PeerBoot, :start, [])
    true = :erpc.call(node, Node, :connect, [node()])
    {pid, node}
  end

  test "a change saved on another node wakes the long poll within 1 s" do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    target = %{org_id: org.id, project_id: prj.id, env_id: env.id, env: env}
    {:ok, m} = Krm.create_monitor(target, %{name: "web-1"}, nil)
    {:ok, token, _} = Krm.mint_token(m, %{}, nil)
    {:ok, auth} = Krm.authenticate(token, nil)
    have = m.config_version_id

    {_pid, peer} = start_peer()
    parent = self()

    poll =
      Task.async(fn ->
        send(parent, :polling)
        Krm.config_poll(auth, have, 10_000)
      end)

    assert_receive :polling
    Process.sleep(50)

    # the other node's commit: a new version row, then its broadcast
    v =
      Repo.insert!(%ConfigVersion{
        monitor_id: m.id,
        env_id: env.id,
        version: 2,
        config: Map.put(Config.defaults(), "max_series", 100),
        sha256: "x",
        inputs: %{}
      })

    Repo.update_all(from(x in Monitor, where: x.id == ^m.id),
      set: [config_version_id: v.id, config_version: 2]
    )

    sent = System.monotonic_time(:millisecond)

    # pg membership may take a moment to reach the peer: re-send until the poll answers
    waker =
      spawn(fn ->
        Stream.repeatedly(fn ->
          :erpc.call(peer, Phoenix.PubSub, :broadcast, [
            Ket.PubSub,
            "krm:monitor:#{m.id}",
            {:krm_config, v.id}
          ])

          Process.sleep(20)
        end)
        |> Stream.run()
      end)

    assert {:ok, %ConfigVersion{id: id}} = Task.await(poll, 5_000)
    Process.exit(waker, :kill)
    assert id == v.id
    assert System.monotonic_time(:millisecond) - sent < 1_000
  end
end
