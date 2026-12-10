defmodule Ket.Cluster.RailwayTest do
  # 27 §12 (#569): the railway strategy's bookkeeping and cookie, the automatic KET_CLUSTER_STRATEGY, the heartbeat
  # fallback, node info, railway_replicas.list and the SIGTERM drain flushing the WAL. Swaps the VM's signal handler
  # and starts the named WAL log: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Config, Ops, Tenancy}
  alias Ket.Boot.Heartbeat
  alias Ket.Cluster.{Drain, NodeInfo, Railway}
  alias Ket.Ingest.WAL.Log
  alias Ket.Ops.Railway.ReplicasList
  alias Ket.Tenancy.{Member, Membership}

  @secret String.duplicate("k", 64)
  @rw %{"RAILWAY_ENVIRONMENT_ID" => "env-1", "RAILWAY_SERVICE_ID" => "svc-1"}
  @pg "postgres://ket:ket@db.railway.internal:5432/ket"

  describe "cookie" do
    test "replicas of one service agree; other environments and services differ; KET_ERLANG_COOKIE wins" do
      c = Railway.cookie(@rw, @secret)
      assert c =~ ~r/\A[A-Z2-7]{32}\z/
      assert Railway.cookie(Map.put(@rw, "RAILWAY_REPLICA_ID", "r-2"), @secret) == c
      refute Railway.cookie(%{@rw | "RAILWAY_ENVIRONMENT_ID" => "env-2"}, @secret) == c
      refute Railway.cookie(%{@rw | "RAILWAY_SERVICE_ID" => "svc-2"}, @secret) == c
      refute Railway.cookie(@rw, String.duplicate("x", 64)) == c

      assert Railway.cookie(Map.put(@rw, "KET_ERLANG_COOKIE", " mine "), @secret) == "mine"
      assert Railway.cookie(%{}, @secret) == nil
      assert Railway.cookie(Map.put(@rw, "KET_RAILWAY", "off"), @secret) == nil
      assert Railway.cookie(@rw, nil) == nil
    end
  end

  describe "automatic strategy (27 §12.1)" do
    test "railway on Railway when the backends allow several nodes" do
      assert {:ok, c} = Config.from_env(Map.put(@rw, "KET_APP_DB_URL", @pg))
      assert c[:cluster_strategy] == :railway and c[:cluster_strategy_note] == nil

      # off Railway, with KET_RAILWAY=off or an explicit choice: untouched
      assert {:ok, c} = Config.from_env(%{"KET_APP_DB_URL" => @pg})
      assert c[:cluster_strategy] == :none

      assert {:ok, c} =
               Config.from_env(Map.merge(@rw, %{"KET_APP_DB_URL" => @pg, "KET_RAILWAY" => "off"}))

      assert c[:cluster_strategy] == :none

      assert {:ok, c} =
               Config.from_env(
                 Map.merge(@rw, %{"KET_APP_DB_URL" => @pg, "KET_CLUSTER_STRATEGY" => "epmd"})
               )

      assert c[:cluster_strategy] == :epmd
    end

    test "DuckDB or a local SQLite file keep none with the warning; an explicit strategy is refused" do
      assert {:ok, c} =
               Config.from_env(
                 Map.merge(@rw, %{"KET_APP_DB_URL" => @pg, "KET_ANALYTICS_DB" => "duckdb"})
               )

      assert c[:cluster_strategy] == :none
      assert c[:cluster_strategy_note] =~ "DuckDB"

      assert {:ok, c} = Config.from_env(Map.put(@rw, "KET_APP_DB_URL", "file:/data/app.db"))
      assert c[:cluster_strategy] == :none
      assert c[:cluster_strategy_note] =~ "local SQLite"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Ket.Cluster.child_specs(cluster_strategy_note: c[:cluster_strategy_note])
        end)

      assert log =~ "clustering is off: the app DB is a local SQLite file"

      for {k, v} <- [{"KET_ANALYTICS_DB", "duckdb"}, {"KET_APP_DB_URL", "file:/data/app.db"}] do
        assert {:error, "KET_CLUSTER_STRATEGY: railway joins several nodes" <> _} =
                 Config.from_env(%{"KET_CLUSTER_STRATEGY" => "railway", k => v})
      end
    end

    test "the topology runs Ket.Cluster.Railway with the private domain and the derived cookie" do
      env = Map.put(@rw, "RAILWAY_PRIVATE_DOMAIN", "ket.railway.internal")

      assert [ket: [strategy: Railway, config: cfg]] =
               Ket.Cluster.topologies(
                 [cluster_strategy: :railway, secret_key_base: @secret],
                 true
               )

      assert Keyword.keys(cfg) == [:query, :node_basename, :cookie]

      assert Railway.config([secret_key_base: @secret], env) == [
               query: "ket.railway.internal",
               node_basename: Ket.Cluster.node_basename(),
               cookie: Railway.cookie(@rw, @secret)
             ]
    end
  end

  describe "discovery bookkeeping" do
    test "first sight is kept, sources are named, three misses in a row make a node gone" do
      {k, []} = Railway.track(%{}, [:ket@a, :ket@b], [:ket@b, :ket@c, node()], 100, 3)
      assert Map.keys(k) |> Enum.sort() == [:ket@a, :ket@b, :ket@c]
      assert k[:ket@b] == %{first_seen: 100, misses: 0, via: ["dns", "heartbeat"]}
      assert k[:ket@c].via == ["heartbeat"]

      # flapping: a node that comes back before the third miss keeps its first sight
      {k, []} = Railway.track(k, [:ket@b], [], 200, 3)
      {k, []} = Railway.track(k, [:ket@b], [], 300, 3)
      assert k[:ket@a].misses == 2
      # c, last seen at 100, misses its third poll; a is back
      {k, [:ket@c]} = Railway.track(k, [:ket@a, :ket@b], [], 400, 3)
      assert k[:ket@a] == %{first_seen: 100, misses: 0, via: ["dns"]}

      {k, []} = Railway.track(k, [:ket@b], [], 500, 3)
      {k, []} = Railway.track(k, [:ket@b], [], 600, 3)
      {k, [:ket@a]} = Railway.track(k, [:ket@b], [], 700, 3)
      assert Map.keys(k) == [:ket@b]
    end

    test "a node named after an address keeps the answers of its own family" do
      v4 = {10, 250, 0, 2}
      v6 = {0xFD12, 0, 0, 0, 0, 0, 0, 2}
      assert Railway.same_family([v6, v4], :"ket@10.250.0.9") == [v4]
      assert Railway.same_family([v6, v4], :"ket@fd12::9") == [v6]
      assert Railway.same_family([v6, v4], :ket@host) == [v6, v4]
    end

    test "heartbeat peers: recent beats of the same basename, without this node" do
      now = System.system_time(:millisecond)
      :ok = Heartbeat.beat("ket@10.250.0.7/h1/42", now - 1_000)
      :ok = Heartbeat.beat("ket@10.250.0.8/h2/43", now - 60_000)
      :ok = Heartbeat.beat("other@10.250.0.9/h3/44", now)
      :ok = Heartbeat.beat("nonode/h4/45", now)

      assert Railway.heartbeat_nodes("ket", now) == [:"ket@10.250.0.7"]
      assert Railway.heartbeat_nodes("other", now) == [:"other@10.250.0.9"]
    end
  end

  describe "railway_replicas.list" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "rw", name: "Rw"})
      m = Repo.insert!(%Member{email: "o@rw.c"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
      %{org: org.id, owner: %Actor{kind: :member, id: m.id, org_id: org.id}}
    end

    test "this node is clustered with its published info", c do
      assert NodeInfo.all()[node()].roles != []

      assert {:ok, out} = Ops.run("railway_replicas.list", c.owner, %{"org_id" => c.org})
      assert out.strategy == "none" and out.polled_at == nil and out.next == nil
      assert [%{state: "clustered", self: true, via: []} = me] = out.items
      assert me.node == to_string(node())
    end

    test "found peers are joining for a minute, then not_clustered; pages follow the node order" do
      info = %{replica_id: "r-1", region: "us-west2", deployment_id: "d-1", roles: ["edge"]}

      snap = %{
        polled_at: 10_000,
        peers: [
          %{
            node: :"ket@10.0.0.8",
            address: "10.0.0.8",
            via: ["dns"],
            first_seen_at: 9_000,
            error: nil
          },
          %{
            node: :"ket@10.0.0.9",
            address: "10.0.0.9",
            via: ["heartbeat"],
            first_seen_at: 1_000 - 60_000,
            error: "unreachable"
          }
        ]
      }

      rows = ReplicasList.rows(%{node() => info}, snap, 10_000)
      by = Map.new(rows, &{&1.node, &1})
      assert by["ket@10.0.0.8"].state == "joining"
      assert %{state: "not_clustered", error: "unreachable"} = by["ket@10.0.0.9"]
      assert %{state: "clustered", region: "us-west2", replica_id: "r-1"} = by[to_string(node())]
      assert Enum.map(rows, & &1.node) == Enum.sort(Enum.map(rows, & &1.node))
    end

    test "pages", c do
      assert {:ok, %{items: [_], next: nil}} =
               Ops.run("railway_replicas.list", c.owner, %{"org_id" => c.org, "limit" => 1})

      assert {:ok, %{items: []}} =
               Ops.run("railway_replicas.list", c.owner, %{
                 "org_id" => c.org,
                 "after" => to_string(node())
               })
    end
  end

  @tag :tmp_dir
  @tag :capture_log
  test "SIGTERM drains, then the stop flushes the WAL before the node exits", %{tmp_dir: dir} do
    start_log = fn id ->
      start_supervised!(
        Supervisor.child_spec({Log, [dir: dir, disk_free: fn _ -> nil end, consumers: []]},
          id: id,
          restart: :temporary
        )
      )
    end

    start_log.(:before)
    test = self()
    on_exit(fn -> Drain.reset() end)

    assert :ok =
             Drain.install(0, fn ->
               GenServer.stop(Log, :shutdown)
               send(test, :stopped)
             end)

    on_exit(fn ->
      :gen_event.swap_handler(:erl_signal_server, {Drain, []}, {:erl_signal_handler, []})
    end)

    acked = :atomics.new(1, [])

    writers =
      for w <- 1..4 do
        Task.async(fn -> append(w, 0, acked, []) end)
      end

    # load: wait for acknowledged records, not for time
    wait_until(fn -> :atomics.get(acked, 1) >= 40 end)
    :gen_event.notify(:erl_signal_server, :sigterm)
    assert_receive :stopped, 5_000
    assert Drain.draining?()

    acked_ids = writers |> Enum.flat_map(&Task.await(&1, 10_000)) |> MapSet.new()
    assert MapSet.size(acked_ids) >= 40

    start_log.(:after)
    {:ok, entries, :eof} = Log.read_range(:start, :end, 1_000_000)
    in_wal = MapSet.new(for {_pos, _env, [id]} <- entries, do: id)
    assert MapSet.subset?(acked_ids, in_wal)
  end

  defp append(w, i, acked, ids) do
    id = {w, i}

    case Log.append("env_rw", [id]) do
      {:ok, _} ->
        :atomics.add(acked, 1, 1)
        append(w, i + 1, acked, [id | ids])

      {:error, _} ->
        ids
    end
  catch
    :exit, _ -> ids
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
