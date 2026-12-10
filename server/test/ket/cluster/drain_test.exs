defmodule Ket.Cluster.DrainTest do
  # 08 §6 (#126): the SIGTERM handler, the version-skew rule and the libcluster topologies. Swaps the VM's signal
  # handler for a moment: not async.
  use ExUnit.Case, async: false

  alias Ket.Cluster.{Drain, Skew}

  setup do
    on_exit(fn -> Drain.reset() end)
  end

  test "SIGTERM drains first, then stops after the delay; the default handler comes back" do
    test = self()
    assert :ok = Drain.install(50, fn -> send(test, :stopped) end)

    on_exit(fn ->
      :gen_event.swap_handler(:erl_signal_server, {Drain, []}, {:erl_signal_handler, []})
    end)

    refute Drain.draining?()
    :gen_event.notify(:erl_signal_server, :sigterm)
    refute_receive :stopped, 20
    assert Drain.draining?()
    assert_receive :stopped, 1_000

    # other signals still reach the handler without stopping anything
    :gen_event.sync_notify(:erl_signal_server, :sighup)
    assert Drain in :gen_event.which_handlers(:erl_signal_server)
  end

  test "releases one minor apart may share a cluster" do
    assert Skew.compatible?("1.4.0", "1.5.2")
    assert Skew.compatible?("1.5.0", "1.4.9")
    assert Skew.compatible?("1.4.0", "1.4.0-rc.1")
    refute Skew.compatible?("1.3.0", "1.5.0")
    refute Skew.compatible?("1.9.0", "2.0.0")
    # unknown versions are not judged
    assert Skew.compatible?("dev", "1.0.0")
  end

  test "the skew guard disconnects a node too far apart and keeps a close one" do
    # unnamed: the application runs the node's own guard
    {:ok, pid} =
      GenServer.start(Skew,
        version: "1.4.0",
        remote: fn n -> {:ok, if(n == :far@x, do: "1.6.0", else: "1.5.0")} end
      )

    on_exit(fn -> Process.exit(pid, :kill) end)
    # Node.disconnect/1 of an unconnected node is a no-op: the log line shows the decision
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, {:nodeup, :near@x})
        send(pid, {:nodeup, :far@x})
        :sys.get_state(pid)
      end)

    assert log =~ "far@x runs Ket 1.6.0"
    refute log =~ "near@x"
  end

  test "topologies follow KET_CLUSTER_STRATEGY on a distributed node" do
    assert Ket.Cluster.topologies([cluster_strategy: :gossip], false) == []
    assert Ket.Cluster.topologies([cluster_strategy: :none], true) == []
    assert Ket.Cluster.topologies([], true) == []

    assert [ket: [strategy: Cluster.Strategy.Kubernetes.DNS, config: cfg]] =
             Ket.Cluster.topologies(
               [cluster_strategy: :k8s_dns, cluster_query: "ket-headless"],
               true
             )

    assert cfg[:service] == "ket-headless" and is_binary(cfg[:application_name])

    assert [ket: [strategy: Cluster.Strategy.Epmd, config: [hosts: [:a@h1, :b@h2]]]] =
             Ket.Cluster.topologies([cluster_strategy: :epmd, cluster_query: "a@h1, b@h2,"], true)

    assert [ket: [strategy: Cluster.Strategy.Gossip, config: [secret: _]]] =
             Ket.Cluster.topologies([cluster_strategy: :gossip], true)
  end
end
