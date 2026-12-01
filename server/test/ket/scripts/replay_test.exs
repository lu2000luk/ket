defmodule Ket.Scripts.ReplayTest do
  # scripts.test and replay (03 §14.4) through the real dispatcher, Runtime.invoke, bridge and test bridge mode,
  # against a stand-in workerd that calls the bridge like the host does. Captures land in a real ClickHouse and a
  # tmp storage root. Node-global state (writer, registry, boot ch_url, storage root): not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.QueryFixture, as: F
  alias Ket.Scripts.{Bridge, Dispatch, Replay, Runtime}
  alias Ket.Scripts.Bridge.{Grants, TestMode}
  alias Ket.Scripts.Observe.Writer
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir
  @calc "scv_calc:000000000001:00000001"
  @throw "scv_throw:000000000001:00000001"

  defmodule Standin do
    @moduledoc false
    # a handler's behaviour comes from its version key `scv_<mode>:...`; `calc` runs the bridge calls listed in
    # ctx.calls ([op, args]) and returns their answers with a + b
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      ctx = Jason.decode!(body)["ctx"]
      [key] = get_req_header(conn, "ket-version-key")
      [inv] = get_req_header(conn, "ket-invocation")
      send(Application.fetch_env!(:ket, :replay_test_pid), {:invoked_ctx, ctx})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      send_resp(conn, 200, Jason.encode!(reply(mode, inv, ctx)))
    end

    defp reply("throw", _inv, ctx),
      do: %{
        error: %{
          name: "RangeError",
          message: "n=#{ctx["n"]} too big",
          stack: "RangeError: x\n    at h (main.js:1:1)"
        },
        effects: [],
        logs: [%{ts: System.os_time(:millisecond), lvl: "error", msg: "n=#{ctx["n"]}"}]
      }

    defp reply("calc", inv, ctx) do
      answers = for [op, args] <- ctx["calls"] || [], do: bridge(inv, op, args)

      %{
        result: %{
          "sum" => (ctx["a"] || 0) + (ctx["b"] || 0),
          "answers" => answers,
          "event" => get_in(ctx, ["event", "name"]),
          "plan" => get_in(ctx, ["event", "props", "plan"])
        },
        effects: [],
        logs: [%{ts: System.os_time(:millisecond), lvl: "info", msg: "sum"}],
        bridge: %{calls: length(answers), us: 10},
        spans:
          for(
            [op, _] <- ctx["calls"] || [],
            do: %{op: op, start_offset_us: 1, dur_us: 2, status: "ok"}
          )
      }
    end

    defp bridge(inv, op, args) do
      sock = Application.fetch_env!(:ket, :replay_test_sock)
      headers = [{"content-type", "application/json"}, {"ket-invocation", inv}]

      {:ok, resp} =
        Finch.build(
          :post,
          "http://bridge/bridge/v1/" <> op,
          headers,
          Jason.encode!(%{args: args}),
          unix_socket: sock
        )
        |> Finch.request(Ket.Scripts.ReplayTest.Finch)

      Jason.decode!(resp.body)
    end
  end

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])
    host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: tmp} do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-rpl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    sock = Path.join(dir, "bridge.sock")
    start_supervised!({Bridge, sock: sock})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    start_supervised!({Finch, name: __MODULE__.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    :ets.insert(:ket_wd_procs, {{:sandbox, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    Application.put_env(:ket, Ket.Storage, root: tmp)
    Application.put_env(:ket, :replay_test_pid, self())
    Application.put_env(:ket, :replay_test_sock, sock)

    on_exit(fn ->
      for k <- [:replay_test_pid, :replay_test_sock], do: Application.delete_env(:ket, k)
      Application.delete_env(:ket, Ket.Storage)
    end)

    {:ok, w} = Ch.start_link(F.conn() ++ [database: fx.db])
    start_supervised!({Writer, conn: w, flush_ms: 3_600_000})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "dev",
        kind: :development
      })

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    handler = fn script, key ->
      %{
        script: script,
        script_id: Ket.ID.generate("scr"),
        priority: 0,
        stable: %{
          deployment_id: Ket.ID.generate("dpl"),
          version_key: key,
          scv_id: key |> String.split(":") |> hd(),
          capabilities: ["kv:write", "events:write", "computed:read"]
        }
      }
    end

    :ok =
      Dispatch.install(env.id, %{
        version: 1,
        project_id: prj.id,
        org_id: org.id,
        hooks: %{
          "crash.report" => [handler.("calc", @calc)],
          "crash.issueCreated" => [handler.("boom", @throw)]
        }
      })

    %{
      env: env,
      org: org,
      prj: prj,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"},
      o: [conn: fx.r]
    }
  end

  defp test_op(c, actor, params),
    do: Ops.run("scripts.test", actor, Map.put(params, "env_id", c.env.id), c.o)

  defp dispatch!(c, hook, ctx) do
    case Dispatch.run(c.env.id, hook, fn -> ctx end, trigger_id: "crs_" <> hook) do
      %Task{} = t -> Task.await(t)
      other -> other
    end
  end

  defp captured(c, hook) do
    :ok = Writer.flush()

    {:ok, %{invocations: [row]}} =
      Ops.run(
        "script_invocations.list",
        c.owner,
        %{"env_id" => c.env.id, "hook" => hook, "captured" => true},
        c.o
      )

    row
  end

  test "replaying a captured invocation reproduces its output (ok and failed)", c do
    assert {:ok, _} =
             Ops.run("script_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => 1
             })

    # load the env's rate on the writer, so the next ok invocation is captured
    Writer.capture_ok_rate(c.env.id)
    :sys.get_state(Writer)

    assert {:ok, %{results: [original]}} = dispatch!(c, "crash.report", %{"a" => 2, "b" => 40})
    assert original["sum"] == 42
    assert_received {:invoked_ctx, %{"a" => 2}}
    row = captured(c, "crash.report")
    assert row.status == "ok"

    assert {:ok, out} = test_op(c, c.owner, %{"from" => %{"inv_id" => row.inv_id}})
    assert out.hook == "crash.report" and out.version_key == @calc and out.mode == "live_read"
    assert out.status == "ok"
    assert out.result == original
    assert out.original["result"] == original
    assert out.matches == %{status: true, result: true, effects: true, reproduced: true}
    assert out.inv_id != row.inv_id
    assert_received {:invoked_ctx, %{"a" => 2, "b" => 40, "invocation" => %{"dryRun" => true}}}

    # failures are always captured, and their replay reproduces the failure
    _ = dispatch!(c, "crash.issueCreated", %{"n" => 7})
    failed = captured(c, "crash.issueCreated")
    assert failed.status == "error" and failed.error.message == "n=7 too big"

    assert {:ok, again} = test_op(c, c.owner, %{"from" => %{"inv_id" => failed.inv_id}})
    assert again.status == "error"
    assert again.error.message == "n=7 too big"
    assert again.matches.reproduced
    assert [%{"lvl" => "error", "msg" => "n=7"}] = again.logs

    # nothing of a test run is recorded
    :ok = Writer.flush()

    assert {:ok, %{invocations: rows}} =
             Ops.run("script_invocations.list", c.owner, %{"env_id" => c.env.id}, c.o)

    assert length(rows) == 2
  end

  test "a fixture with the mock bridge: writes become would-do effects, reads answer from mocks",
       c do
    usr = Ket.ID.encode("usr", <<7::128>>)

    calls = [
      ["user.kv.get", %{"user" => usr, "keys" => ["base"]}],
      ["user.kv.cas", %{"user" => usr, "key" => "base", "value" => 5, "idem" => "i1"}],
      ["user.kv.incr", %{"user" => usr, "key" => "n", "by" => 2, "idem" => "i2"}],
      ["events.trigger", %{"name" => "upgraded", "props" => %{"plan" => "pro"}}],
      [
        "net.fetch",
        %{
          "url_ref" => "https://api.example.com/hook?token=abcdef123456",
          "method" => "POST",
          "body_b64" => Base.encode64(~s({"x":1}))
        }
      ],
      ["computed.list", %{}],
      ["cohorts.list", %{}]
    ]

    assert {:ok, out} =
             test_op(c, c.owner, %{
               "hook" => "crash.report",
               "version_key" => @calc,
               "fixture" => %{"a" => 1, "b" => 2, "calls" => calls},
               "mocks" => %{
                 "kv" => %{"base" => 3},
                 "fetch" => [
                   %{
                     "url" => "https://api.example.com/",
                     "status" => 201,
                     "body" => %{"ok" => true}
                   }
                 ]
               }
             })

    assert out.status == "ok" and out.mode == "mock" and out.matches == nil
    assert out.result["sum"] == 3

    assert [get, cas, incr, trigger, fetch, echo, denied] = out.result["answers"]
    assert get == %{"ok" => true, "data" => %{"values" => %{"base" => %{"v" => 3, "ver" => 1}}}}
    assert cas == %{"ok" => true, "data" => %{"ok" => true, "ver" => 2}}
    assert incr == %{"ok" => true, "data" => %{"value" => 2, "ver" => 1}}
    assert %{"ok" => true, "data" => %{"id" => "evt_" <> _}} = trigger
    assert %{"ok" => true, "data" => %{"status" => 201, "body_b64" => b64}} = fetch
    assert Base.decode64!(b64) == ~s({"ok":true})
    # unmocked read in mock mode; and capabilities still apply (cohorts:read is not granted)
    assert %{"code" => "unavailable"} = echo
    assert %{"code" => "forbidden_capability"} = denied

    assert [
             %{op: "kv.set", key: "base", from: 3, to: 5},
             %{op: "kv.incr", key: "n", from: nil, to: 2},
             %{op: "events.trigger", name: "upgraded", props: %{"plan" => "pro"}},
             %{op: "net.fetch", method: "POST", url: url, body_preview: ~s({"x":1})}
           ] = out.would_do

    assert url =~ "[redacted]" and not (url =~ "abcdef123456")
    assert [%{"op" => "user.kv.get"} | _] = out.spans
  end

  test "live_read runs reads for real and still only records writes", c do
    calls = [["computed.list", %{}], ["events.trigger", %{"name" => "x"}]]

    assert {:ok, out} =
             test_op(c, c.owner, %{
               "hook" => "crash.report",
               "fixture" => %{"calls" => calls},
               "bridge" => "live_read"
             })

    assert [%{"ok" => true, "data" => %{}}, %{"ok" => true}] = out.result["answers"]
    assert [%{op: "events.trigger", name: "x"}] = out.would_do
    # the deployed handler of the hook was picked
    assert out.version_key == @calc and out.script == "calc"
  end

  test "a version not deployed here reads mocks only unless the caller may grant its capabilities",
       c do
    target = %{env_id: c.env.id, project_id: c.prj.id, org_id: c.org.id}

    base = %{
      hook: "crash.report",
      version_key: "scv_calc:000000000002:00000001",
      capabilities: ["computed:read"],
      fixture: %{"calls" => [["computed.list", %{}]]}
    }

    assert {:error, %Ket.Error{code: :forbidden}} =
             Replay.run(target, Map.put(base, :bridge, "live_read"), c.o)

    assert {:ok, %{mode: "mock"}} = Replay.run(target, base, c.o)

    assert {:ok, %{mode: "live_read"}} =
             Replay.run(
               target,
               Map.merge(base, %{bridge: "live_read", live_read_undeployed: true}),
               c.o
             )
  end

  test "secret values are scrubbed from captures; late logs reach the test output",
       c do
    secret = "vendor-key-0123456789abcdef"

    {:ok, _} =
      Ket.Secrets.create(
        %{org_id: c.org.id, project_id: c.prj.id},
        %{name: "VENDOR", values: %{c.env.id => secret}},
        "test"
      )

    assert {:ok, _} =
             Ops.run("script_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => 1
             })

    Writer.capture_ok_rate(c.env.id)
    :sys.get_state(Writer)

    calls = [
      ["secrets.get", %{"name" => "VENDOR"}],
      ["events.trigger", %{"name" => "x", "props" => %{"k" => secret}}],
      [
        "invocation.complete",
        %{
          "logs" => [%{"lvl" => "info", "msg" => "late with " <> secret}],
          "errors" => [%{"name" => "E", "message" => "boom"}]
        }
      ]
    ]

    # the capture of a deployed invocation keeps no secret value
    assert {:ok, _} = dispatch!(c, "crash.report", %{"calls" => [hd(calls)]})
    row = captured(c, "crash.report")

    assert {:ok, %{capture: cap}} =
             Ops.run(
               "script_invocations.get",
               c.owner,
               %{"env_id" => c.env.id, "inv_id" => row.inv_id},
               c.o
             )

    refute Jason.encode!(cap.output) =~ secret
    assert Jason.encode!(cap.output) =~ "[secret:VENDOR]"

    # scripts.test never reads the vault (the fixture's literal is the caller's own); late lines join its logs
    assert {:ok, out} =
             test_op(c, c.owner, %{
               "hook" => "crash.report",
               "fixture" => %{"calls" => calls},
               "bridge" => "live_read"
             })

    assert [%{"code" => "unavailable"} | _] = out.result["answers"]
    assert [%{op: "events.trigger"}] = out.would_do
    assert Enum.any?(out.logs, &(&1["msg"] == "late with " <> secret))
    assert Enum.any?(out.logs, &(&1["msg"] == "late error E: boom"))
  end

  test "captures and test runs never hold a secret's plaintext; a test never reads the vault",
       c do
    {:ok, _} =
      Ket.Secrets.create(
        %{org_id: c.owner.org_id, project_id: c.env.project_id},
        %{name: "STRIPE_KEY", values: %{c.env.id => "sk_live_plaintext_42"}},
        "test"
      )

    assert {:ok, _} =
             Ops.run("script_settings.update", c.owner, %{
               "env_id" => c.env.id,
               "capture_ok_rate" => 1
             })

    Writer.capture_ok_rate(c.env.id)
    :sys.get_state(Writer)
    calls = [["secrets.get", %{"name" => "STRIPE_KEY"}]]

    # the deployed hook gets the value and returns it; its capture keeps it masked
    assert {:ok, %{results: [res]}} = dispatch!(c, "crash.report", %{"calls" => calls})
    assert [%{"ok" => true, "data" => %{"value" => "sk_live_plaintext_42"}}] = res["answers"]
    row = captured(c, "crash.report")

    assert {:ok, out} = test_op(c, c.owner, %{"from" => %{"inv_id" => row.inv_id}})
    assert out.mode == "live_read"
    refute inspect(out) =~ "sk_live_plaintext_42"
    assert [%{"data" => %{"value" => "[secret:STRIPE_KEY]"}}] = out.original["result"]["answers"]
    # live_read too: secrets.get answers only from mocks.secrets
    assert [%{"code" => "unavailable"}] = out.result["answers"]

    assert {:ok, mocked} =
             test_op(c, c.owner, %{
               "hook" => "crash.report",
               "fixture" => %{"calls" => calls},
               "bridge" => "live_read",
               "mocks" => %{"secrets" => %{"STRIPE_KEY" => "sk_test_mock"}}
             })

    assert [%{"ok" => true, "data" => %{"value" => "sk_test_mock"}}] = mocked.result["answers"]
  end

  test "a test invocation never writes through a connector, and ext.call is a would-do" do
    call = %{capabilities: ["connectors:write"]}
    assert {:ok, :prefer_write} = Grants.connector(call, "main")
    assert {:ok, :read} = Grants.connector(Map.put(call, :test, %{mode: :live_read}), "main")

    granted = %{grants: %{"connectors" => %{"main" => "write"}}, test: %{mode: :mock}}
    assert {:ok, :read} = Grants.connector(granted, "main")

    for mode <- [:live_read, :mock] do
      test = %{mode: mode, mocks: %{"ops" => %{"ext.call" => %{"v" => 1}}}, sink: self()}
      real = fn -> flunk("ext.call ran in a test") end

      assert {:ok, %{"v" => 1}} =
               TestMode.run(test, %{inv: "inv_t"}, "ext.call", %{"name" => "f"}, real)

      assert_received {:ket_would_do, "inv_t", %{op: "ext.call", args: %{"name" => "f"}}}
    end
  end

  test "replay from a stored event rebuilds the ctx", %{fx: fx} = c do
    {:ok, bin} = Ket.ID.decode(c.env.id, "env")
    env_uuid = Ecto.UUID.load!(bin)

    :ok =
      F.events(fx, [
        {"e-replay", 3, "signup", "2026-11-20 10:00:00", env: env_uuid, props: %{plan: "pro"}}
      ])

    %{rows: [[uuid]]} =
      Ch.query!(fx.w, "SELECT toString(uuid) FROM #{fx.db}.events WHERE distinct_id = 'e-replay'")

    assert {:ok, out} =
             test_op(c, c.owner, %{"version_key" => @calc, "from" => %{"event_id" => uuid}})

    assert out.hook == "events.trigger:signup"
    assert out.status == "ok"
    assert out.result["event"] == "signup" and out.result["plan"] == "pro"

    assert_received {:invoked_ctx,
                     %{
                       "event" => %{"id" => ^uuid, "name" => "signup"},
                       "user" => %{"id" => "usr_" <> _}
                     }}
  end

  test "bad requests", c do
    assert {:error, %Ket.Error{code: :invalid_input}} =
             test_op(c, c.owner, %{
               "fixture" => %{},
               "from" => %{"inv_id" => Ket.ID.generate("inv")}
             })

    assert {:error, %Ket.Error{code: :invalid_input}} =
             test_op(c, c.owner, %{"hook" => "crash.report"})

    assert {:error, %Ket.Error{code: :unavailable}} =
             test_op(c, c.owner, %{
               "hook" => "crash.report",
               "source" => "export default {}",
               "fixture" => %{}
             })

    assert {:error, %Ket.Error{code: :not_found}} =
             test_op(c, c.owner, %{"hook" => "crash.regressed", "fixture" => %{}})

    assert {:error, %Ket.Error{code: :not_found}} =
             test_op(c, c.owner, %{"from" => %{"inv_id" => Ket.ID.generate("inv")}})

    assert {:error, %Ket.Error{code: :not_found}} =
             test_op(c, c.owner, %{
               "from" => %{"event_id" => Ecto.UUID.generate()},
               "version_key" => @calc
             })

    assert {:error, %Ket.Error{code: :invalid_input}} =
             test_op(c, c.owner, %{"hook" => "nope.hook", "fixture" => %{}})

    assert {:error, %Ket.Error{code: :forbidden}} =
             test_op(c, c.viewer, %{"hook" => "crash.report", "fixture" => %{}})
  end
end
