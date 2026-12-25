defmodule Ket.Peering.ScriptTest do
  # utils.ket.connect and utils.obs behind the bridge (21 §10, #413): Ket.Scripts.Bridge.Dispatch as a deployed
  # script calls it, against the in-test peer over real HTTP and a fake Tempo. What the runtime sends for each
  # method is pinned in runtime/script-api/test/shim.test.ts.
  use Ket.AnalyticsCase, repo: true

  import Ket.Test.PeerWorld, only: [events: 2, otlp: 3, spans: 1, update_share: 2, handshake: 1]

  alias Ket.{ID, Ops}
  alias Ket.Scripts.Bridge.Dispatch
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Capabilities, Scratch}
  alias Ket.Test.{ConnectorsFixture, FakeObs, PeerInstance, PeerWorld}

  setup_all do
    %{fx: PeerWorld.analytics()}
  end

  setup do
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    :ok
  end

  @share %{
    "data_kinds" => ~w(events users traces logs metrics flags computed insights),
    "ops" =>
      ~w(flags.* users.* computed.* insights.* alert_rules.list projects.list events.capture),
    "mode" => "read_write",
    "pii" => "raw",
    "sql" => true
  }

  # an invocation of a deployment granted `caps`
  defp script(c, caps, over \\ %{}) do
    Map.merge(
      %{
        inv: "inv_h413_" <> Base.encode16(:crypto.strong_rand_bytes(4)),
        variant: :background,
        capabilities: Capabilities.grants(caps),
        grants: caps,
        org_id: c.local.org,
        project_id: c.local.project,
        env_id: c.local.env,
        scv_id: "scv_test",
        deadline_mono_ms: System.monotonic_time(:millisecond) + 60_000,
        trace: nil
      },
      over
    )
  end

  defp op(call, name, input \\ %{}, extra \\ %{}),
    do:
      Dispatch.run(
        call,
        "ket_peers.op",
        Map.merge(%{"peer" => "partner", "op" => name, "input" => input}, extra)
      )

  defp sql(call, query, extra \\ %{}),
    do:
      Dispatch.run(
        call,
        "ket_peers.sql",
        Map.merge(%{"peer" => "partner", "query" => query}, extra)
      )

  defp flag(key),
    do: %{
      "key" => key,
      "name" => key,
      "value_type" => "boolean",
      "variants" => [%{"key" => "on", "value" => true}, %{"key" => "off", "value" => false}]
    }

  @read %{"ketPeers" => %{"partner" => "read"}}
  @write %{"ketPeers" => %{"partner" => "write"}}

  describe "client.op" do
    test "a read runs in the peer's environment and names its users; a write needs the grant" do
      c = PeerWorld.world(@share)
      read = script(c, @read)

      # env_id and project_id are the peer's, filled in
      assert {:ok, %{"flags" => []}} = op(read, "flags.list")

      assert {:error, :forbidden_capability, msg, %{capability: "ketPeers.partner: write"}} =
               op(read, "flags.create", flag("f1"))

      assert msg =~ "capabilities({ ketPeers"
      refute Enum.any?(PeerInstance.calls(c.peer), &(&1.path =~ "flags.create"))

      write = script(c, @write)
      assert {:ok, %{"key" => "f1"}} = op(write, "flags.create", flag("f1"))
      assert {:ok, %{"flags" => [%{"key" => "f1"}]}} = op(read, "flags.list")

      # {app_id} is that user's id in the peer's environment, not in this one
      assert {:ok, %{"user_id" => id, "value" => 7}} =
               op(write, "computed.set", %{"key" => "score", "value" => 7}, %{
                 "user" => %{"app_id" => "u1"}
               })

      assert id == ID.derive_user(c.remote.env, :app_user, "u1")
      assert id != ID.derive_user(c.local.env, :app_user, "u1")

      # capabilities("all") covers every peer
      assert {:ok, %{"flags" => [_]}} = op(script(c, %{"all" => true}), "flags.list")

      assert {:error, :invalid_input, _, _} =
               op(read, "users.get", %{}, %{"user" => %{"id" => 1}})

      # what the runtime's users.get reads as null: the user is missing, not the peer or its environment
      assert {:error, :not_found, _, %{remote_details: %{"field" => "user"}}} =
               op(read, "users.get", %{}, %{"user" => %{"app_id" => "nobody"}})
    end

    test "no grant, another peer, an unknown peer; an Op of the org needs no id" do
      c = PeerWorld.world(@share)

      # nothing here names the org of the share: the peer fills it in
      assert {:ok, %{"rules" => _}} =
               op(script(c, @read), "alert_rules.list", %{}, %{"env" => "prod"})

      # a share reaches projects, never the whole org
      assert {:error, :forbidden_capability, _, %{reason: "scope", peer_scope: _}} =
               op(script(c, @read), "projects.list")

      assert {:error, :forbidden_capability, _, _} =
               op(script(c, %{"obs" => "read"}), "flags.list")

      other = script(c, %{"ketPeers" => %{"else" => "write"}})

      assert {:error, :forbidden_capability, msg, %{capability: "ketPeers.partner"}} =
               op(other, "flags.list")

      assert msg =~ "partner"

      assert {:error, :not_found, msg, %{reason: "peer"}} =
               op(other, "flags.list", %{}, %{"peer" => "else"})

      assert msg =~ "Integrations"
    end

    test "what the share does not allow is forbidden_capability with peer_scope" do
      c =
        PeerWorld.world(%{
          "data_kinds" => ["flags"],
          "ops" => ["flags.*"],
          "mode" => "read_write"
        })

      write = script(c, @write)

      # known from the cached list: the peer is not asked
      before = length(PeerInstance.calls(c.peer))

      assert {:error, :forbidden_capability, msg, %{peer_scope: scope}} =
               op(write, "cohorts.list")

      assert %{"peer" => "partner", "op" => "cohorts.list", "data_kinds" => ["flags"]} = scope
      assert msg =~ "ket_shares.update"
      assert length(PeerInstance.calls(c.peer)) == before

      # narrowed since the handshake: the peer refuses
      :ok = update_share(c, %{"mode" => "read"})

      assert {:error, :forbidden_capability, _, %{peer_scope: %{"op" => "flags.create"}} = d} =
               op(write, "flags.create", flag("f1"))

      assert d.reason == "mode"
    end

    test "a slow peer is deadline_exceeded, and no call starts without time left" do
      c = PeerWorld.world(@share)

      assert {:error, :deadline_exceeded, msg, %{reason: "peer_timeout"}} =
               op(script(c, @read), "flags.list", %{}, %{"timeout_ms" => 1})

      assert msg =~ ".background"

      # the hook's deadline wins over a longer timeoutMs
      late = script(c, @read, %{deadline_mono_ms: System.monotonic_time(:millisecond) + 2})

      assert {:error, :deadline_exceeded, _, _} =
               op(late, "flags.list", %{}, %{"timeout_ms" => 60_000})

      # and so does the instance's setting
      boot = Application.get_env(:ket, :boot, [])
      on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
      Application.put_env(:ket, :boot, Keyword.put(boot, :peering_call_timeout_ms, 1))

      assert {:error, :deadline_exceeded, msg, %{reason: "peer_timeout"}} =
               op(script(c, @read), "flags.list", %{}, %{"timeout_ms" => 60_000})

      assert msg =~ "KET_PEERING_CALL_TIMEOUT_MS"
      Application.put_env(:ket, :boot, boot)

      n = length(PeerInstance.calls(c.peer))
      over = script(c, @read, %{deadline_mono_ms: System.monotonic_time(:millisecond) - 1})
      assert {:error, :deadline_exceeded, _, _} = op(over, "flags.list")
      assert {:error, :deadline_exceeded, _, _} = sql(over, "SELECT 1")
      assert length(PeerInstance.calls(c.peer)) == n
    end

    test "cached hooks, scratch runs and tests never write; a test reads mocks" do
      c = PeerWorld.world(@share)

      cached = script(c, @write, %{cached: true})
      assert {:ok, _} = op(cached, "flags.list")
      assert {:error, :read_only_cached_hook, _, _} = op(cached, "flags.create", flag("f1"))

      scratch = fn read_only ->
        script(c, @write, %{
          grants: nil,
          scratch: %{
            actor: c.local.actor,
            read_only: read_only,
            run_id: "inv_1",
            sink: self(),
            mask: nil
          }
        })
      end

      assert {:error, :forbidden_capability, _, %{reason: "scratch_read_only"}} =
               op(scratch.(true), "flags.create", flag("f1"))

      live = %{mode: :live_read, mocks: %{}, sink: self()}
      test = script(c, @write, %{test: live})
      assert {:ok, %{}} = op(test, "flags.create", flag("f1"))
      inv = test.inv

      assert_received {:ket_would_do, ^inv,
                       %{op: "ket_peers.op", args: %{"op" => "flags.create"}}}

      assert {:ok, %{"flags" => []}} = op(test, "flags.list")

      # the deployment's grant holds in a test too
      assert {:error, :forbidden_capability, _, _} =
               op(script(c, @read, %{test: live}), "flags.create", flag("f1"))

      mocks = %{"ops" => %{"ket_peers.op:partner:flags.list" => %{"flags" => "mock"}}}
      mock = script(c, @write, %{test: %{mode: :mock, mocks: mocks, sink: self()}})
      assert {:ok, %{"flags" => "mock"}} = op(mock, "flags.list")
      assert {:error, :unavailable, msg, _} = op(mock, "computed.get", %{"key" => "k"})
      assert msg =~ "ket_peers.op:partner:computed.get"

      # with allow_writes a scratch run writes, as its member
      assert {:ok, %{"key" => "f1"}} = op(scratch.(false), "flags.create", flag("f1"))
    end

    test "a sync request-path hook has the connector queries of its limits" do
      c = PeerWorld.world(@share)
      call = script(c, @read, %{request_path: true, variant: :sync})
      assert {:ok, _} = op(call, "flags.list")
      assert {:ok, _} = op(call, "flags.list")
      assert {:error, :quota_exceeded, _, _} = op(call, "flags.list")
    end
  end

  describe "client.sql and client.info" do
    test "KetQL and the raw dialect read; nothing else runs; rows are objects" do
      c = PeerWorld.world(@share)
      events(c.remote.env, [%{"event" => "buy", "app_user_id" => "u1"}])
      call = script(c, @read)

      assert {:ok, %{"rows" => [row], "columns" => ["event", "n"], "rowCount" => 1} = r} =
               sql(
                 call,
                 "SELECT event, count() AS n FROM events WHERE event = {e:String} GROUP BY event",
                 %{"params" => %{"e" => "buy"}}
               )

      assert %{"event" => "buy", "n" => n} = row
      assert to_string(n) == "1"
      assert %{"command" => "select", "truncated" => false} = r

      assert {:ok, %{"rowCount" => 1}} =
               sql(call, "SELECT count(*) AS n FROM events", %{"dialect" => "raw"})

      for q <- ["DROP TABLE events", "INSERT INTO events (event) VALUES ('x')"],
          do: assert({:error, :invalid_input, _, _} = sql(call, q))

      assert {:error, :invalid_input, msg, _} =
               sql(call, "SELECT 1", %{"env" => "nope"})

      assert msg =~ "shop/prod"
      assert {:error, :invalid_input, _, _} = sql(call, "SELECT 1", %{"dialect" => "mysql"})

      # a share without sql
      :ok = update_share(c, %{"sql" => false})

      assert {:error, :forbidden_capability, _, %{peer_scope: %{"peer" => "partner"}}} =
               sql(call, "SELECT count() AS n FROM events")
    end

    test "info is the last handshake, without a call" do
      c = PeerWorld.world(@share)
      n = length(PeerInstance.calls(c.peer))

      assert {:ok, info} =
               Dispatch.run(script(c, @read), "ket_peers.info", %{"peer" => "partner"})

      assert info["instanceId"] == c.peer.id
      assert %{"mode" => "read_write", "sql" => true, "expiresAt" => nil} = info
      assert [%{"slug" => "prod", "project" => "shop", "id" => id}] = info["environments"]
      assert id == c.remote.env
      assert "flags" in info["dataKinds"]
      assert length(PeerInstance.calls(c.peer)) == n
    end
  end

  test "utils.obs: one query over Ket, the peer and a fake Tempo; PromQL, LogQL and TraceQL of the env" do
    c = PeerWorld.world(@share)
    on_exit(ConnectorsFixture.allow_hosts())
    now = System.os_time(:millisecond)
    otlp(c.local.env, :traces, spans([{"a1", "1", "web", %{}, now - 60_000}]))
    otlp(c.remote.env, :traces, spans([{"a2", "2", "shop", %{}, now - 60_000}]))

    f = FakeObs.start(%{spans: []}, "tok")
    on_exit(fn -> FakeObs.stop(f) end)

    {:ok, _} =
      Ops.run("integrations.create", c.local.actor, %{
        "org_id" => c.local.org,
        "env_id" => c.local.env,
        "kind" => "tempo",
        "name" => "tempo",
        "config" => %{"base_url" => f.url},
        "credentials" => %{"bearer_token" => "tok"}
      })

    obs = script(c, %{"obs" => "read"})
    query = %{"shape" => "trace_search", "query" => %{}, "timeout_ms" => 5000}

    assert {:ok, %{result: %{"traces" => traces}, sources: sources}} =
             Dispatch.run(obs, "obs.query", query)

    assert Enum.sort(for t <- traces, do: t["root_service"]) == ["shop", "web"]
    assert length(sources) == 3 and Enum.all?(sources, &(&1.status == "ok"))
    assert {:ok, %{sources: [_, _, _]}} = Dispatch.run(obs, "obs.sources", %{})

    # a vendor that is down is one failed source, not a failed query
    FakeObs.stop(f)

    assert {:ok, %{partial: true, result: %{"traces" => [_, _]}}} =
             Dispatch.run(obs, "obs.query", Map.put(query, "query", %{"limit" => 50}))

    assert {:ok, %{result_type: "scalar"}} =
             Dispatch.run(obs, "obs.promql", %{"kind" => "query", "query" => "1 + 1"})

    assert {:ok, %{result_type: "streams"}} =
             Dispatch.run(obs, "obs.logql", %{"query" => ~s({service_name="web"})})

    assert {:ok, %{traces: [%{root_service: "web"}]}} =
             Dispatch.run(obs, "obs.traceql", %{"query" => "{ }"})

    for op <- ~w(obs.query obs.sources obs.promql obs.logql obs.traceql) do
      assert {:error, :forbidden_capability, _, _} = Dispatch.run(script(c, @read), op, query)
    end

    # metrics alone keeps its PromQL and gets nothing else
    metrics = script(c, %{"metrics" => "read"})
    assert {:ok, _} = Dispatch.run(metrics, "obs.promql", %{"kind" => "query", "query" => "1"})
    assert {:error, :forbidden_capability, _, _} = Dispatch.run(metrics, "obs.logql", query)
  end

  test "a member's scratch run has the peers its own integrations permission gives" do
    c = PeerWorld.world(@share)

    caps =
      Scratch.ceiling(c.local.actor, Map.take(script(c, %{}), [:org_id, :project_id, :env_id]))

    assert "obs:read" in caps
    assert "ket_peers:read" in caps
  end

  describe "ket types" do
    test "ketPeers has each Op of the share with its input and output" do
      c = PeerWorld.world(%{"data_kinds" => ["flags"], "ops" => ["flags.*"]})
      input = %{"project_id" => c.local.project, "env_id" => c.local.env}

      assert {:ok, %{env_d_ts: dts, counts: %{"ketPeers" => 1}}} =
               Ops.run("script_types.generate", c.local.actor, input)

      assert dts =~ ~s(  ketPeers: { "partner": { ops: { )
      assert dts =~ ~r/"flags\.get": \{ input: \{ "env_id"\?: string; .*"key": string/
      # a read share: no writes, so none to call
      refute dts =~ ~s("flags.create")

      # without env_id: those of every environment of the project
      assert {:ok, %{counts: %{"ketPeers" => 1}}} =
               Ops.run("script_types.generate", c.local.actor, Map.delete(input, "env_id"))

      # the types follow the share at the next handshake
      :ok = update_share(c, %{"ops" => ["flags.list"]})
      handshake(c)
      assert {:ok, %{env_d_ts: dts}} = Ops.run("script_types.generate", c.local.actor, input)
      refute dts =~ ~s("flags.get")
    end
  end
end
