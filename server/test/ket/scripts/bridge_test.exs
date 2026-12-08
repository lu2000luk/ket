defmodule Ket.Scripts.BridgeTest do
  # Contract tests of the bridge (03 §5): the real listener on a unix socket, HTTP/1.1 like the host speaks it.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.Flags.Store
  alias Ket.Growth.Offers
  alias Ket.Scripts.{Bridge, Capabilities, HookCatalog, Runtime}
  alias Ket.Scripts.Bridge.Handlers
  alias Ket.{Shard, Tenancy}

  defmodule Profiles do
    @moduledoc false
    @behaviour Ket.Shard.ProfileSource
    @impl true
    def profile_for_eval(env_id, user_id) do
      send(Application.fetch_env!(:ket, :bridge_test_pid), {:profile_for, env_id, user_id})
      {:ok, %{props: %{"plan" => "pro"}, event_counts: %{"signup" => 3}, last_seen: 5}}
    end
  end

  defmodule Echo do
    @moduledoc false
    def call(call, args),
      do: {:ok, %{args: args, env_id: call.env_id, request_id: call.request_id}}

    def boom(_call, _args), do: raise("secret_value")
    def fail(_call, _args), do: {:error, Ket.Error.new(:conflict, "taken", %{key: "k"})}
  end

  setup do
    start_supervised!(Ket.Scripts.Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-br-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    sock = Path.join(dir, "bridge.sock")
    start_supervised!({Bridge, sock: sock})
    start_supervised!({Finch, name: __MODULE__.Finch})

    Application.put_env(:ket, :bridge_test_pid, self())

    Application.put_env(:ket, :bridge_ops, %{
      "test.echo" => {nil, {Echo, :call}},
      "test.boom" => {nil, {Echo, :boom}},
      "test.fail" => {nil, {Echo, :fail}},
      "test.validate" => {"flags:read", {:op, "flags.validate_expression"}},
      "test.denied" => {"users:read", {:op, "flags.validate_expression"}},
      "test.standin" => {"users:read", {:op, "flags.validate_expression", "flags:read"}}
    })

    Application.put_env(:ket, Ket.Shard, profile_source: Profiles)

    on_exit(fn ->
      Application.delete_env(:ket, :bridge_ops)
      Application.delete_env(:ket, :bridge_test_pid)
      Application.put_env(:ket, Ket.Shard, [])
      Shard.flush()
    end)

    %{sock: sock}
  end

  # --- helpers -------------------------------------------------------------------------------------------------

  defp invocation(opts \\ []) do
    inv = Ket.ID.generate("inv")
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :in_ms, 10_000)

    :ets.insert(
      :ket_inflight,
      {inv, {:default, 0}, "boot", deadline, "scv_x:000000000001:00000001",
       Keyword.get(opts, :status, :running)}
    )

    unless opts[:no_ctx] do
      Bridge.put_context(
        inv,
        Map.merge(
          %{
            env_id: Ket.ID.generate("env"),
            project_id: Ket.ID.generate("prj"),
            org_id: Ket.ID.generate("org"),
            scv_id: Ket.ID.generate("scv"),
            capabilities: ["users:read", "kv:write", "flags:read"]
          },
          Map.new(opts)
        )
      )
    end

    inv
  end

  defp post(sock, path, inv, body, headers \\ []) do
    raw = if is_binary(body), do: body, else: Jason.encode!(body)
    base = [{"content-type", "application/json"} | headers]
    base = if inv, do: [{"ket-invocation", inv} | base], else: base

    {:ok, resp} =
      Finch.build(:post, "http://bridge" <> path, base, raw, unix_socket: sock)
      |> Finch.request(__MODULE__.Finch)

    {resp.status, Map.new(resp.headers), Jason.decode!(resp.body)}
  end

  defp op(sock, inv, op, args), do: post(sock, "/bridge/v1/" <> op, inv, %{args: args})

  defp ctx(inv), do: elem(hd(:ets.lookup(:ket_bridge_ctx, inv)), 1)

  defp until(fun, stop \\ System.monotonic_time(:millisecond) + 3_000) do
    cond do
      r = fun.() -> r
      System.monotonic_time(:millisecond) > stop -> flunk("not met in time")
      true -> Process.sleep(10) && until(fun, stop)
    end
  end

  # --- transport -----------------------------------------------------------------------------------------------

  test "the socket is mode 0600", %{sock: sock} do
    assert Bitwise.band(File.stat!(sock).mode, 0o777) == 0o600
  end

  @tag :capture_log
  test "a restarted listener rebinds its socket (the old file is removed first)", %{sock: sock} do
    {_, old, _, _} =
      Enum.find(Supervisor.which_children(Bridge), &(elem(&1, 0) == :listener))

    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}

    until(fn ->
      match?(
        {_, pid, _, _} when is_pid(pid) and pid != old,
        Enum.find(Supervisor.which_children(Bridge), &(elem(&1, 0) == :listener))
      )
    end)

    assert Bitwise.band(File.stat!(sock).mode, 0o777) == 0o600
    assert {200, _, _} = op(sock, invocation(), "test.echo", %{})
  end

  test "success is {ok, data}; errors are problem+json with a code", %{sock: sock} do
    inv = invocation()

    assert {200, h, %{"ok" => true, "data" => %{"args" => %{"a" => 1}}}} =
             op(sock, inv, "test.echo", %{a: 1})

    assert h["content-type"] =~ "application/json"

    assert {409, h,
            %{
              "code" => "conflict",
              "detail" => "taken",
              "details" => %{"key" => "k"},
              "status" => 409
            }} =
             op(sock, inv, "test.fail", %{})

    assert h["content-type"] =~ "application/problem+json"
  end

  test "a missing args object defaults to {} and a non-object body is invalid_input", %{
    sock: sock
  } do
    inv = invocation()
    assert {200, _, %{"data" => %{"args" => %{}}}} = post(sock, "/bridge/v1/test.echo", inv, %{})
    assert {400, _, %{"code" => "invalid_input"}} = post(sock, "/bridge/v1/test.echo", inv, "[1]")

    assert {400, _, %{"code" => "invalid_input"}} =
             post(sock, "/bridge/v1/test.echo", inv, "not json")

    assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "test.echo", [1])
  end

  test "a crashing handler is upstream_error and leaks nothing", %{sock: sock} do
    inv = invocation()

    assert {502, _, %{"code" => "upstream_error", "detail" => "internal error"} = body} =
             op(sock, inv, "test.boom", %{})

    refute inspect(body) =~ "secret_value"
  end

  test "an unknown op is not_found, a malformed op name invalid_input, an unknown route not_found",
       %{sock: sock} do
    inv = invocation()
    assert {404, _, %{"code" => "not_found"}} = op(sock, inv, "nope.nothing", %{})
    assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "Bad-Op", %{})
    assert {404, _, %{"code" => "not_found"}} = post(sock, "/elsewhere", inv, %{})
  end

  test "bridge call metrics label unknown and malformed op names as invalid", %{sock: sock} do
    pid = self()
    id = "bridge-label-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:ket, :scripts, :bridge, :call, :stop],
      fn _, _, meta, _ ->
        send(pid, {:label, meta.op})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    inv = invocation()
    op(sock, inv, "nope.nothing", %{})
    assert_receive {:label, "invalid"}
    op(sock, inv, "Bad-Op", %{})
    assert_receive {:label, "invalid"}
    op(sock, inv, "test.echo", %{})
    assert_receive {:label, "test.echo"}
  end

  test "a body over 1 MiB is rejected", %{sock: sock} do
    inv = invocation()
    big = Jason.encode!(%{args: %{s: String.duplicate("x", 1_100_000)}})
    assert {400, _, %{"code" => "invalid_input"}} = post(sock, "/bridge/v1/test.echo", inv, big)
  end

  # --- authority (:ket_inflight) -------------------------------------------------------------------------------

  test "calls without a live invocation are forbidden", %{sock: sock} do
    assert {403, _, %{"code" => "forbidden_capability"}} = op(sock, nil, "test.echo", %{})

    assert {403, _, %{"code" => "forbidden_capability"}} =
             op(sock, "inv_unknown", "test.echo", %{})

    finished = invocation()
    :ets.delete(:ket_inflight, finished)

    assert {403, _, %{"code" => "forbidden_capability", "detail" => "invocation_ended" <> _}} =
             op(sock, finished, "test.echo", %{})

    killed = invocation(status: :killed)
    assert {403, _, %{"code" => "forbidden_capability"}} = op(sock, killed, "test.echo", %{})

    # an invocation the dispatcher gave no context cannot be placed in an environment
    assert {403, _, %{"code" => "forbidden_capability"}} =
             op(sock, invocation(no_ctx: true), "test.echo", %{})
  end

  test "a running invocation past its deadline may only report (invocation.complete) within the tail",
       %{sock: sock} do
    # a hook that overran: the runtime is still waiting on workerd, so the row is :running past its deadline
    late = invocation(in_ms: -100)
    assert {408, _, %{"code" => "deadline_exceeded"}} = op(sock, late, "test.echo", %{})

    assert {408, _, %{"code" => "deadline_exceeded"}} =
             post(sock, "/bridge/v1/batch", late, %{ops: [%{op: "test.echo"}, %{op: "test.echo"}]})

    assert {200, _, %{"ok" => true}} = op(sock, late, "invocation.complete", %{})
    assert {408, _, _} = op(sock, invocation(in_ms: -6_000), "invocation.complete", %{})
  end

  # --- the real in-flight lifecycle: Runtime.invoke against a fake workerd ---------------------------------------

  defmodule FakeWorkerd do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn
    def init(o), do: o

    def call(conn, _) do
      [inv] = get_req_header(conn, "ket-invocation")
      send(Application.fetch_env!(:ket, :bridge_test_pid), {:invoked, inv})
      # the watchdog killed it while the host still answered
      if get_req_header(conn, "ket-hook") == ["killed"],
        do: :ets.update_element(:ket_inflight, inv, {6, :killed})

      if get_req_header(conn, "ket-hook") == ["timeout"],
        do: send_resp(conn, 504, ~s({"error":"deadline"})),
        else: send_resp(conn, 200, ~s({"result":null,"effects":[],"logs":[],"pending":1}))
    end
  end

  describe "after the invocation returned (03 §5.3 tail)" do
    setup %{sock: sock} do
      wd = Path.join(Path.dirname(sock), "wd.sock")

      start_supervised!(
        {Bandit, plug: FakeWorkerd, ip: {:local, wd}, port: 0, startup_log: false}
      )

      start_supervised!({Finch, name: Runtime.Finch})
      :persistent_term.put({Runtime, :max_inflight}, 4)
      :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
      :ok
    end

    defp run(hook) do
      ctx = %{
        env_id: Ket.ID.generate("env"),
        project_id: Ket.ID.generate("prj"),
        org_id: Ket.ID.generate("org"),
        scv_id: Ket.ID.generate("scv")
      }

      assert {:ok, %{"pending" => 1}} =
               Runtime.invoke("scv_x:000000000001:00000001", hook, %{v: 1},
                 deadline_ms: 10_000,
                 bridge_ctx: ctx
               )

      assert_received {:invoked, inv}
      inv
    end

    test "floating calls and invocation.complete are accepted until deadline + tail, then swept",
         %{sock: sock} do
      inv = run("test.hook")
      assert [{^inv, _, _, _, _, :finished}] = :ets.lookup(:ket_inflight, inv)

      assert {200, _, %{"ok" => true}} = op(sock, inv, "test.echo", %{})

      assert {200, _, %{"results" => [%{"ok" => true}, %{"ok" => true}]}} =
               post(sock, "/bridge/v1/batch", inv, %{
                 ops: [%{op: "test.echo"}, %{op: "test.echo"}]
               })

      assert {200, _, %{"ok" => true}} = op(sock, inv, "invocation.complete", %{})

      # time passes: the row's deadline + tail is behind us
      :ets.update_element(:ket_inflight, inv, {4, System.monotonic_time(:millisecond) - 5_001})

      assert {403, _, %{"detail" => "invocation_ended" <> _}} = op(sock, inv, "test.echo", %{})
      assert {403, _, _} = op(sock, inv, "invocation.complete", %{})

      # the watchdog's tick sweeps it
      until(fn -> :ets.lookup(:ket_inflight, inv) == [] end)
    end

    test "a timed-out invocation gets no tail (timing out never widens authority)", %{sock: sock} do
      ctx = %{
        env_id: Ket.ID.generate("env"),
        project_id: Ket.ID.generate("prj"),
        org_id: Ket.ID.generate("org"),
        scv_id: Ket.ID.generate("scv")
      }

      assert {:error, %Ket.Error{code: :script_timeout}} =
               Runtime.invoke("scv_x:000000000001:00000001", "timeout", %{},
                 deadline_ms: 10_000,
                 bridge_ctx: ctx
               )

      assert_received {:invoked, inv}
      assert :ets.lookup(:ket_inflight, inv) == []
      assert {403, _, %{"detail" => "invocation_ended" <> _}} = op(sock, inv, "test.echo", %{})
    end

    test "a malformed bridge context frees the reserved in-flight slot" do
      assert_raise ArgumentError, fn ->
        Runtime.invoke("scv_x:000000000001:00000001", "test.hook", %{},
          deadline_ms: 10_000,
          bridge_ctx: %{env_id: "env_x"}
        )
      end

      assert [{_, _, _, _, :ready, 0}] = :ets.lookup(:ket_wd_procs, {:default, 0})
    end

    test "a killed invocation gets no tail", %{sock: sock} do
      inv = run("killed")
      assert :ets.lookup(:ket_inflight, inv) == []
      assert {403, _, %{"detail" => "invocation_ended" <> _}} = op(sock, inv, "test.echo", %{})
      assert {403, _, _} = op(sock, inv, "invocation.complete", %{})
    end
  end

  test "an op needs its capability; a write capability covers read", %{sock: sock} do
    inv = invocation(capabilities: ["kv:write"])

    assert {403, _, %{"code" => "forbidden_capability", "detail" => d}} =
             op(sock, inv, "users.get", %{ref: "usr_x"})

    assert d =~ "users:read"
    # kv:write covers kv:read: the call reaches the handler (which rejects the empty args)
    assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "user.kv.get", %{})
    assert {403, _, _} = op(sock, invocation(capabilities: []), "user.kv.get", %{})
  end

  test "the per-invocation call cap is quota_exceeded", %{sock: sock} do
    inv = invocation(max_calls: 3)
    for _ <- 1..3, do: assert({200, _, _} = op(sock, inv, "test.echo", %{}))
    assert {429, _, %{"code" => "quota_exceeded"}} = op(sock, inv, "test.echo", %{})
    # other invocations are not affected
    assert {200, _, _} = op(sock, invocation(), "test.echo", %{})
    # rejected calls count too
    bad = invocation(max_calls: 2)
    assert {404, _, _} = op(sock, bad, "nope.nothing", %{})
    assert {400, _, _} = op(sock, bad, "Bad-Op", %{})
    assert {429, _, _} = op(sock, bad, "test.echo", %{})
    assert_raise ArgumentError, fn -> invocation(variant: :weird) end
    # request-path hooks get 10 by default
    rp = invocation(request_path: true)
    for _ <- 1..10, do: assert({200, _, _} = op(sock, rp, "test.echo", %{}))
    assert {429, _, _} = op(sock, rp, "test.echo", %{})
  end

  test "finished invocations are swept from the bridge tables", %{sock: sock} do
    inv = invocation()
    op(sock, inv, "test.echo", %{})
    :ets.delete(:ket_inflight, inv)
    # old enough to sweep
    :ets.update_element(:ket_bridge_ctx, inv, {3, System.monotonic_time(:millisecond) - 60_000})
    send(registry_pid(), :sweep)

    until(fn ->
      :ets.lookup(:ket_bridge_ctx, inv) == [] and :ets.lookup(:ket_bridge_calls, inv) == []
    end)
  end

  defp registry_pid do
    {_, pid, _, _} =
      Enum.find(Supervisor.which_children(Bridge), &(elem(&1, 0) == Bridge.Registry))

    pid
  end

  # --- unavailable ops -----------------------------------------------------------------------------------------

  test "ops whose context is not built yet answer unavailable", %{sock: sock} do
    inv =
      invocation(
        capabilities:
          ~w(kv:write users:write events:write connectors:write computed:write jobs:write ai:write flags:write offers:write messaging:send)
      )

    for name <-
          ~w(jobs.enqueue ai.complete journeys.enroll),
        do:
          assert(
            {503, _, %{"code" => "unavailable", "detail" => "not available yet: " <> _}} =
              op(sock, inv, name, %{})
          )

    # ctx.user.offers runs the offers Ops (#119): a call without a user is refused
    for name <- ~w(offers.grant offers.revoke),
        do: assert({400, _, %{"code" => "invalid_input"}} = op(sock, inv, name, %{}))

    # ext.call is served by loaded Elixir hook modules (#60): an unknown name is not_found
    assert {404, _, %{"code" => "not_found"}} = op(sock, inv, "ext.call", %{"name" => "nope"})

    assert {403, _, _} = op(sock, invocation(capabilities: []), "flags.evaluate", %{})
  end

  test "net.fetch takes a raw body without being parsed", %{sock: sock} do
    inv = invocation()

    # a secret ref URL with no such secret is refused before anything is sent
    assert {404, _, %{"code" => "not_found"}} =
             post(sock, "/bridge/v1/net.fetch", inv, "raw bytes", [
               {"ket-target-url", "https://ket-secret.invalid/hook"}
             ])
  end

  test "net.fetch from utils.fetch (no ket-target-url) is a normal JSON envelope", %{sock: sock} do
    assert {400, _, %{"code" => "invalid_input"}} =
             post(sock, "/bridge/v1/net.fetch", invocation(), "raw bytes", [])
  end

  # --- hook allowlists and per-variant limits (03 §5.3, §5.4) ---------------------------------------------------

  test "the hook variant's op allowlist: other ops are forbidden_capability", %{sock: sock} do
    inv = invocation(hook: "insights.transform:t", ops_allowed: [])

    assert {403, _, %{"code" => "forbidden_capability", "detail" => d}} =
             op(sock, inv, "test.echo", %{})

    assert d =~ "insights.transform:t"
    only = invocation(hook: "computed.compute:x", ops_allowed: ["test.echo"])
    assert {200, _, _} = op(sock, only, "test.echo", %{})
    assert {403, _, _} = op(sock, only, "log.flush", %{lines: []})
    # a batch checks every op
    {200, _,
     %{
       "results" => [
         %{"ok" => true},
         %{"ok" => false, "error" => %{"code" => "forbidden_capability"}}
       ]
     }} =
      post(sock, "/bridge/v1/batch", only, %{
        ops: [%{op: "test.echo"}, %{op: "log.flush", args: %{lines: []}}]
      })
  end

  test "per-variant limits: calls, net.fetch calls and response bytes", %{sock: sock} do
    limits = %{bridge_calls: 4, net_fetch: 1, appdb_query: 1, response_bytes: 400}
    inv = invocation(limits: limits)
    assert {200, _, _} = op(sock, inv, "test.echo", %{a: 1})
    # the second net.fetch is over its own counter (the first fails on its URL, it still counts)
    assert {400, _, _} = op(sock, inv, "net.fetch", %{url_ref: "ftp://x"})

    assert {429, _, %{"code" => "quota_exceeded", "detail" => d}} =
             op(sock, inv, "net.fetch", %{url_ref: "https://x.example"})

    assert d =~ "net.fetch"

    bytes = invocation(limits: limits)
    assert {200, _, _} = op(sock, bytes, "test.echo", %{pad: String.duplicate("a", 200)})

    assert {429, _, %{"detail" => d}} =
             op(sock, bytes, "test.echo", %{pad: String.duplicate("a", 200)})

    assert d =~ "response bytes"

    # defaults by variant: request-path sync 10 calls, durable 1000
    assert Bridge.Dispatch.limits(%{variant: :sync, request_path: true}).bridge_calls == 10
    assert Bridge.Dispatch.limits(%{variant: :durable}).net_fetch == 100
    assert Bridge.Dispatch.limits(%{variant: :background, max_calls: 7}).bridge_calls == 7
  end

  test "appdb.query runs Ket.Connectors under its own counter", %{sock: sock} do
    limits = %{bridge_calls: 10, net_fetch: 1, appdb_query: 1, response_bytes: 4000}
    inv = invocation(limits: limits, capabilities: ["connectors:read"])
    args = %{connector: "main", kind_op: "get", payload: %{args: ["k"]}}
    # the invocation's project has no such connector (test/ket/connectors_test.exs runs real ones)
    assert {404, _, %{"code" => "not_found"}} = op(sock, inv, "appdb.query", args)
    assert {429, _, %{"code" => "quota_exceeded"}} = op(sock, inv, "appdb.query", args)
  end

  # --- events.trigger / users.set_props (server-side ingest) ----------------------------------------------------

  describe "events" do
    setup do
      Ket.IngestWALMemory.reset()
      :ok
    end

    defp appended(env) do
      for {^env, events} <- Ket.IngestWALMemory.appended(),
          e <- events,
          do: if(is_tuple(elem(e, 0)), do: elem(e, 0), else: e)
    end

    test "events.trigger appends a verified script event with its chain, depth and data", %{
      sock: sock
    } do
      inv =
        invocation(
          capabilities: ["events:write"],
          script: "billing",
          hook: "crash.report",
          depth: 1,
          chain: ["x|events.trigger:a"]
        )

      env = ctx(inv).env_id
      uuid = Ecto.UUID.generate()
      id = "evt_" <> String.replace(uuid, "-", "")
      ts = System.os_time(:millisecond) - 1_000

      assert {200, _, %{"data" => %{"id" => ^id}}} =
               op(sock, inv, "events.trigger", %{
                 name: "invoice_paid",
                 user: %{app_id: "alice"},
                 props: %{amount: 5},
                 data: %{source: "crash"},
                 id: id,
                 ts: ts
               })

      assert [ev] = appended(env)

      assert {"invoice_paid", ^ts, nil, "alice"} =
               {elem(ev, 0), elem(ev, 1), elem(ev, 2), elem(ev, 3)}

      assert Ecto.UUID.load!(elem(ev, 7)) == uuid
      assert elem(ev, tuple_size(ev) - 1) == true

      assert %{
               "amount" => 5,
               "$source" => "script",
               "$script" => "billing",
               "$script_depth" => 2,
               "$script_chain" => ["x|events.trigger:a", "billing|crash.report"],
               "$script_data" => %{"source" => "crash"}
             } = props = Jason.decode!(elem(ev, 8))

      assert Ket.Scripts.Dispatch.origin(props, :sk) == %{
               depth: 2,
               chain: ["x|events.trigger:a", "billing|crash.report"]
             }

      # a retry with the same id is acknowledged and not appended again
      assert {200, _, _} =
               op(sock, inv, "events.trigger", %{
                 name: "invoice_paid",
                 user: %{app_id: "alice"},
                 id: id
               })

      assert [_] = appended(env)
    end

    test "loop protection: depth over 3 is forbidden_capability", %{sock: sock} do
      inv = invocation(capabilities: ["events:write"], depth: 3)

      assert {403, _, %{"code" => "forbidden_capability", "detail" => "depth" <> _}} =
               op(sock, inv, "events.trigger", %{name: "x", user: %{app_id: "a"}})

      assert appended(ctx(inv).env_id) == []
    end

    test "users and arguments: the invocation's usr_ id, anonymous ids, bad input, capability", %{
      sock: sock
    } do
      inv = invocation(capabilities: ["events:write", "users:write"], app_user: "bob")
      env = ctx(inv).env_id
      bob = Ket.ID.derive_user(env, :app_user, "bob")

      assert {200, _, _} = op(sock, inv, "events.trigger", %{name: "a", user: bob})

      assert {200, _, _} =
               op(sock, inv, "events.trigger", %{name: "b", user: %{anonymous_id: "anon-1"}})

      assert [{"a", "bob"}, {"b", nil}] = for(e <- appended(env), do: {elem(e, 0), elem(e, 3)})

      for bad <- [
            %{name: "", user: %{app_id: "a"}},
            %{name: "x", user: Ket.ID.generate("usr")},
            %{name: "x", user: %{app_id: "a"}, id: "nope"},
            %{name: "x", user: %{app_id: "a"}, props: [1]},
            %{name: "x", user: %{app_id: "a"}, data: %{big: String.duplicate("d", 17_000)}},
            %{name: String.duplicate("n", 201), user: %{app_id: "a"}}
          ],
          do:
            assert({400, _, %{"code" => "invalid_input"}} = op(sock, inv, "events.trigger", bad))

      assert {403, _, _} =
               op(sock, invocation(capabilities: ["users:write"]), "events.trigger", %{name: "x"})

      # users.set_props: a $set event; nothing to set is a no-op
      assert {200, _, _} =
               op(sock, inv, "users.set_props", %{
                 user: bob,
                 set: %{plan: "pro"},
                 set_once: %{first: 1},
                 unset: ["old"]
               })

      assert {200, _, _} = op(sock, inv, "users.set_props", %{user: bob})
      assert [_, _, set] = appended(env)
      assert {"$set", "bob"} == {elem(set, 0), elem(set, 3)}
      assert Jason.decode!(elem(set, 9)) == %{"plan" => "pro"}
      assert Jason.decode!(elem(set, 10)) == %{"first" => 1}
      assert elem(set, 11) == ["old"]
      assert {400, _, _} = op(sock, inv, "users.set_props", %{user: bob, unset: [1]})

      assert {403, _, _} =
               op(sock, invocation(capabilities: ["users:read"]), "users.set_props", %{user: bob})
    end

    test "an unavailable WAL is unavailable", %{sock: sock} do
      Ket.IngestWALMemory.fail(true)
      on_exit(fn -> Ket.IngestWALMemory.fail(false) end)

      assert {503, _, %{"code" => "unavailable"}} =
               op(sock, invocation(capabilities: ["events:write"]), "events.trigger", %{
                 name: "x",
                 user: %{app_id: "a"}
               })
    end
  end

  # --- net.fetch (03 §5.5) -----------------------------------------------------------------------------------------

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn
    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)

      send(
        Application.fetch_env!(:ket, :bridge_test_pid),
        {:upstream, conn.method, conn.request_path, Map.new(conn.req_headers), body}
      )

      if conn.request_path == "/chunked" do
        {:ok, conn} = conn |> put_resp_header("x-up", "1") |> send_chunked(200) |> chunk("abc")
        {:ok, conn} = chunk(conn, "def")
        conn
      else
        conn
        |> put_resp_header("x-up", "1")
        |> put_resp_content_type("application/octet-stream")
        |> send_resp(201, <<0, 1, 2>> <> body)
      end
    end
  end

  describe "net.fetch" do
    setup do
      bandit =
        start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})

      {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.put(boot, :scripts_allow_http, true))
      Application.put_env(:ket, Bridge.NetFetch, allow_hosts: ["127.0.0.1"])

      on_exit(fn ->
        Application.put_env(:ket, :boot, boot)
        Application.delete_env(:ket, Bridge.NetFetch)
      end)

      %{url: "http://127.0.0.1:#{port}/hook?x=1"}
    end

    test "the JSON form: method, headers, base64 bodies both ways, status and headers back", %{
      sock: sock,
      url: url
    } do
      inv = invocation()

      assert {200, _, %{"data" => %{"status" => 201, "headers" => h, "body_b64" => b64}}} =
               op(sock, inv, "net.fetch", %{
                 url_ref: url,
                 method: "post",
                 headers: %{"X-A" => "b", "Host" => "evil"},
                 body_b64: Base.encode64("hello")
               })

      assert Base.decode64!(b64) == <<0, 1, 2>> <> "hello"
      assert h["x-up"] == "1"
      assert_received {:upstream, "POST", "/hook", req, "hello"}
      assert req["x-a"] == "b" and req["host"] =~ "127.0.0.1"
      refute Map.has_key?(req, "idempotency-key")
    end

    test "durable invocations send an Idempotency-Key on non-GET requests", %{
      sock: sock,
      url: url
    } do
      inv = invocation(variant: :durable, idempotency_key: "k1")
      assert {200, _, _} = op(sock, inv, "net.fetch", %{url_ref: url, method: "POST"})
      assert_received {:upstream, "POST", _, %{"idempotency-key" => "k1:1"}, _}
      assert {200, _, _} = op(sock, inv, "net.fetch", %{url_ref: url, method: "PUT"})
      assert_received {:upstream, "PUT", _, %{"idempotency-key" => "k1:2"}, _}

      assert {200, _, _} =
               op(sock, inv, "net.fetch", %{
                 url_ref: url,
                 headers: %{"idempotency-key" => "mine"},
                 method: "DELETE"
               })

      assert_received {:upstream, "DELETE", _, %{"idempotency-key" => "mine"}, _}
      assert {200, _, _} = op(sock, inv, "net.fetch", %{url_ref: url})
      assert_received {:upstream, "GET", _, get, _}
      refute Map.has_key?(get, "idempotency-key")
    end

    test "a durable fetch's key takes the shim's program-order seq, not the arrival order", %{
      sock: sock,
      url: url
    } do
      inv = invocation(variant: :durable, idempotency_key: "k2")
      # the shim's second fetch arrives first
      assert {200, _, _} = op(sock, inv, "net.fetch", %{url_ref: url, method: "POST", seq: 2})
      assert_received {:upstream, "POST", _, %{"idempotency-key" => "k2:2"}, _}

      {:ok, %{status: 201}} =
        Finch.build(
          :post,
          "http://bridge/bridge/v1/net.fetch",
          [{"ket-invocation", inv}, {"ket-target-url", url}, {"ket-seq", "1"}],
          "a",
          unix_socket: sock
        )
        |> Finch.request(__MODULE__.Finch)

      assert_received {:upstream, "POST", _, %{"idempotency-key" => "k2:1"}, "a"}
    end

    test "the raw form from the host's Egress entrypoint passes HTTP through", %{
      sock: sock,
      url: url
    } do
      inv = invocation()

      {:ok, resp} =
        Finch.build(
          :put,
          "http://bridge/bridge/v1/net.fetch",
          [
            {"ket-invocation", inv},
            {"ket-target-url", url},
            {"content-type", "text/plain"}
          ],
          "raw",
          unix_socket: sock
        )
        |> Finch.request(__MODULE__.Finch)

      assert resp.status == 201
      assert resp.body == <<0, 1, 2>> <> "raw"
      assert {"x-up", "1"} in resp.headers
      assert_received {:upstream, "PUT", "/hook", req, "raw"}
      refute Enum.any?(Map.keys(req), &String.starts_with?(&1, "ket-"))
    end

    test "a chunked upstream: framing and hop-by-hop headers are not copied back", %{
      sock: sock,
      url: url
    } do
      url = String.replace(url, "/hook", "/chunked")
      inv = invocation()

      assert {200, _, %{"data" => %{"headers" => h, "body_b64" => b64}}} =
               op(sock, inv, "net.fetch", %{url_ref: url})

      assert Base.decode64!(b64) == "abcdef"
      assert h["x-up"] == "1"
      refute Map.has_key?(h, "transfer-encoding")

      {:ok, resp} =
        Finch.build(
          :get,
          "http://bridge/bridge/v1/net.fetch",
          [
            {"ket-invocation", inv},
            {"ket-target-url", url}
          ],
          nil,
          unix_socket: sock
        )
        |> Finch.request(__MODULE__.Finch)

      assert resp.status == 200
      assert resp.body == "abcdef"
      assert {"x-up", "1"} in resp.headers
      assert Enum.count(resp.headers, fn {k, _} -> k == "transfer-encoding" end) <= 1
      assert Enum.count(resp.headers, fn {k, _} -> k == "content-length" end) <= 1
    end

    test "the egress guard, schemes, secrets and bad input", %{sock: sock, url: url} do
      Application.delete_env(:ket, Bridge.NetFetch)
      inv = invocation()

      assert {403, _,
              %{"code" => "forbidden_capability", "details" => %{"reason" => "egress_blocked"}}} =
               op(sock, inv, "net.fetch", %{url_ref: url})

      assert {403, _, _} = op(sock, inv, "net.fetch", %{url_ref: "http://169.254.169.254/latest"})
      refute_received {:upstream, _, _, _, _}

      boot = Application.get_env(:ket, :boot, [])
      Application.put_env(:ket, :boot, Keyword.delete(boot, :scripts_allow_http))
      assert {400, _, %{"detail" => d}} = op(sock, inv, "net.fetch", %{url_ref: url})
      assert d =~ "https"

      for bad <- [
            %{url_ref: "ftp://x.example"},
            %{url_ref: "https://x.example", method: "TRACE"},
            %{url_ref: "https://x.example", headers: %{"a" => 1}},
            %{url_ref: "https://x.example", body_b64: "%%%"},
            %{}
          ],
          do: assert({400, _, _} = op(sock, invocation(), "net.fetch", bad))

      # secret refs and sign resolve against the project's secrets (net_fetch_test.exs); none exist here
      assert {404, _, %{"details" => %{"reason" => "secret"}}} =
               op(sock, inv, "net.fetch", %{
                 url_ref: "https://x.example",
                 headers: %{"authorization" => "https://ket-secret.invalid/tok"}
               })

      assert {404, _, _} =
               op(sock, invocation(), "net.fetch", %{
                 url_ref: "https://x.example",
                 sign: %{secret: "s"}
               })
    end
  end

  # --- flags (05 §6.2, §10) ------------------------------------------------------------------------------------

  describe "flags" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{project_id: prj.id, slug: "p", name: "P", kind: :production})

      sys = %Ket.Actor{kind: :system, id: "system", org_id: org.id}

      {:ok, _} =
        Store.create(prj.id, %{key: "beta", name: "beta", value_type: "boolean"}, sys)

      {:ok, _} = Store.toggle(env.id, "beta", true, sys)
      {:ok, _} = Store.update(env.id, "beta", %{allow_user_overrides: true}, sys)

      inv = fn caps, extra ->
        invocation(
          [org_id: org.id, project_id: prj.id, env_id: env.id, capabilities: caps] ++ extra
        )
      end

      %{inv: inv, env: env.id, org: org.id, prj: prj.id}
    end

    test "ctx.user.offers: grant, active and revoke run the offers Ops as the script", %{
      sock: sock,
      inv: inv,
      env: env,
      prj: prj
    } do
      {:ok, _} =
        Offers.create(prj, %{
          key: "winback",
          name: "W",
          kind: "percent_off",
          constraints: %{"max" => 30}
        })

      w = inv.(["offers:write", "offers:read"], app_user: "alice")
      alice = Ket.ID.derive_user(env, :app_user, "alice")
      grant = %{key: "winback", user: %{app_id: "alice"}, value: 20, ttl_ms: 60_000, idem: "i1"}

      assert {200, _, %{"data" => %{"status" => "granted"}}} = op(sock, w, "offers.grant", grant)

      assert {200, _, %{"data" => %{"status" => "exists"}}} =
               op(sock, w, "offers.grant", %{grant | idem: "i2"})

      assert {400, _, _} = op(sock, w, "offers.grant", %{grant | value: 90, idem: "i3"})

      assert {:ok, %{value: %{"value" => 20, "source" => "script:scv_" <> _}}} =
               Ket.UserKV.get(env, alice, "$offer.winback")

      assert {200, _, %{"data" => [%{"key" => "winback", "value" => 20, "expiresAt" => exp}]}} =
               op(sock, w, "offers.active", %{user: alice})

      assert is_integer(exp)
      assert {200, _, _} = op(sock, w, "offers.revoke", %{key: "winback", user: alice})
      assert {200, _, %{"data" => []}} = op(sock, w, "offers.active", %{user: alice})

      assert ["offers.grant", "offers.revoke"] =
               Ket.Repo.all(
                 from e in Ket.Audit.Entry,
                   where: e.op in ["offers.grant", "offers.revoke"] and e.actor_kind == "script",
                   order_by: [e.inserted_at, e.id],
                   select: e.op
               )
    end

    test "flags.evaluate, flags.override set and clear, read back by evaluation", %{
      sock: sock,
      inv: inv,
      env: env
    } do
      w = inv.(["flags:write"], app_user: "alice")
      alice = Ket.ID.derive_user(env, :app_user, "alice")

      eval = fn ->
        until(fn ->
          case op(sock, w, "flags.evaluate", %{key: "beta", user: %{app_id: "alice"}}) do
            {200, _, %{"data" => data}} -> data
            _ -> nil
          end
        end)
      end

      assert %{"value" => false} = eval.()

      assert {200, _, _} =
               op(sock, w, "flags.override", %{
                 key: "beta",
                 user: alice,
                 variant: "on",
                 ttl_ms: 60_000
               })

      assert {:ok,
              %{value: %{"variant" => "on", "expiresAt" => exp, "source" => "script:scv_" <> _}}} =
               Ket.UserKV.get(env, alice, "$flags.beta")

      assert is_integer(exp)
      assert %{"value" => true, "reasonDetail" => "OVERRIDE"} = eval.()
      # the invocation's own user by usr_ id is evaluated with its app id
      assert {200, _, %{"data" => %{"value" => true}}} =
               op(sock, w, "flags.evaluate", %{key: "beta", user: alice})

      assert {200, _, _} =
               op(sock, w, "flags.override", %{
                 key: "beta",
                 user: %{app_id: "alice"},
                 variant: nil
               })

      assert {:ok, nil} = Ket.UserKV.get(env, alice, "$flags.beta")

      # a no-op clear writes no audit row; clearing an unknown flag is a typo
      assert {200, _, _} =
               op(sock, w, "flags.override", %{key: "beta", user: alice, variant: nil})

      assert {404, _, _} =
               op(sock, w, "flags.override", %{key: "nope", user: alice, variant: nil})

      # the bridge op runs the override Ops: audited as the script actor (OD-53)
      audits =
        Ket.Repo.all(
          from e in Ket.Audit.Entry,
            where: e.op in ["flags.set_user_override", "flags.clear_user_override"],
            order_by: [e.inserted_at, e.id]
        )

      assert [
               %{
                 actor_kind: "script",
                 changes: %{"variant" => [nil, "on"], "user_id" => [nil, ^alice]}
               },
               %{actor_kind: "script", changes: %{"variant" => ["on", nil]}}
             ] = audits

      assert {400, _, _} =
               op(sock, w, "flags.override", %{key: "beta", user: alice, variant: "nope"})

      assert {404, _, _} = op(sock, w, "flags.evaluate", %{key: "nope"})

      assert {404, _, _} =
               op(sock, w, "flags.override", %{key: "nope", user: alice, variant: "on"})

      assert {400, _, _} = op(sock, w, "flags.override", %{key: "beta", user: alice, variant: 5})

      assert {403, _, _} =
               op(sock, inv.(["flags:read"], []), "flags.override", %{
                 key: "beta",
                 user: alice,
                 variant: "on"
               })

      assert {403, _, _} = op(sock, inv.([], []), "flags.evaluate", %{key: "beta"})
    end

    test "flags.override of a flag that ignores overrides: stored, with a warning in the result and the log",
         %{
           sock: sock,
           inv: inv,
           env: env,
           org: org
         } do
      sys = %Ket.Actor{kind: :system, id: "system", org_id: org}
      prj = Tenancy.get_environment(env).project_id
      {:ok, _} = Store.create(prj, %{key: "gamma", name: "gamma", value_type: "boolean"}, sys)
      w = inv.(["flags:write"], app_user: "alice")
      alice = Ket.ID.derive_user(env, :app_user, "alice")

      # new flags start disabled with allow_user_overrides off: both conditions are named
      assert {200, _, %{"data" => data}} =
               op(sock, w, "flags.override", %{key: "gamma", user: alice, variant: "on"})

      assert %{"ignored" => true, "ignored_reason" => "overrides_disabled", "warning" => warning} =
               data

      assert warning =~ "allow_user_overrides is off for gamma"
      assert warning =~ "gamma is disabled"
      assert {:ok, %{value: %{"variant" => "on"}}} = Ket.UserKV.get(env, alice, "$flags.gamma")

      # the warning also goes to the invocation log (a test sink stands in for script_logs)
      call =
        Map.merge(ctx(w), %{
          inv: w,
          deadline_mono_ms: System.monotonic_time(:millisecond) + 5_000,
          test: %{sink: self()}
        })

      assert {:ok, %{warning: ^warning}} =
               Handlers.flags_override(call, %{
                 "key" => "gamma",
                 "user" => alice,
                 "variant" => "off"
               })

      assert_receive {:ket_late, ^w, %{logs: [%{"lvl" => "warn", "msg" => msg}]}}
      assert msg =~ "allow_user_overrides is off for gamma"

      # served flag: no warning, nothing logged
      assert {:ok, %{warning: nil, ignored: false}} =
               Handlers.flags_override(call, %{
                 "key" => "beta",
                 "user" => alice,
                 "variant" => "on"
               })

      refute_received {:ket_late, _, _}
    end

    test "flags.set_state: allow_script_control, toggle and rollout in one Op, audited as the script",
         %{
           sock: sock,
           inv: inv,
           env: env,
           org: org
         } do
      member = Ket.ID.generate("mem")
      w = inv.(["flags:write"], on_behalf_of: member)
      kill = %{key: "beta", enabled: false, comment: "auto-kill: new server crash"}

      assert {403, _,
              %{
                "code" => "forbidden_capability",
                "details" => %{"reason" => "script_control_disabled"}
              }} = op(sock, w, "flags.set_state", kill)

      sys = %Ket.Actor{kind: :system, id: "system"}
      rules = [%{"id" => "r1", "expr" => "true", "serve" => "on"}]

      {:ok, _} =
        Store.update(env, "beta", %{allow_script_control: true, rules: rules}, sys)

      assert {200, _, %{"data" => %{"enabled" => false, "version" => v}}} =
               op(sock, w, "flags.set_state", kill)

      # nothing to change: no new version, no new revision
      assert {200, _, %{"data" => %{"version" => ^v}}} = op(sock, w, "flags.set_state", kill)

      # no rule splits yet, so the rule is named; its fixed serve becomes a rollout of that variant
      assert {400, _, %{"code" => "invalid_input"}} =
               op(sock, w, "flags.set_state", %{key: "beta", rollout: %{percent: 5}, comment: "c"})

      assert {200, _,
              %{
                "data" => %{
                  "enabled" => true,
                  "rules" => [%{"id" => "r1", "rollout" => 25_000, "split" => [["on", 100_000]]}]
                }
              }} =
               op(sock, w, "flags.set_state", %{
                 key: "beta",
                 enabled: true,
                 rollout: %{rule_id: "r1", percent: 25},
                 comment: "ramp"
               })

      # now the only splitting rule is found without its id; fractions of a percent are kept
      assert {200, _, %{"data" => %{"rules" => [%{"rollout" => 12_500}]}}} =
               op(sock, w, "flags.set_state", %{
                 key: "beta",
                 rollout: %{percent: 12.5},
                 comment: "half back"
               })

      assert {200, _, %{"data" => %{"default_serve" => %{"rollout" => 0}}}} =
               op(sock, w, "flags.set_state", %{
                 key: "beta",
                 rollout: %{rule_id: "$default", percent: 0},
                 comment: "default"
               })

      for bad <- [
            %{key: "beta", comment: "nothing"},
            %{key: "beta", enabled: true},
            %{key: "beta", enabled: true, comment: ""},
            %{key: "beta", rollout: %{percent: 101}, comment: "c"},
            %{key: "beta", enabled: true, comment: "c", rules: []}
          ],
          do: assert({400, _, _} = op(sock, w, "flags.set_state", bad), inspect(bad))

      assert {404, _, _} =
               op(sock, w, "flags.set_state", %{
                 key: "beta",
                 rollout: %{rule_id: "nope", percent: 1},
                 comment: "c"
               })

      assert {404, _, _} =
               op(sock, w, "flags.set_state", %{key: "nope", enabled: true, comment: "c"})

      assert {403, _, _} = op(sock, inv.(["flags:read"], []), "flags.set_state", kill)

      # audited as the script on behalf of its deployer, with the comment; the revision log keeps it too
      entries =
        Repo.all(
          from e in Ket.Audit.Entry,
            where: e.op == "flags.set_state" and e.env_id == ^env,
            order_by: e.inserted_at
        )

      assert length(entries) == 5
      first = Enum.find(entries, & &1.changes["enabled"])
      assert first.actor_kind == "script" and first.on_behalf_of == member
      assert String.starts_with?(first.actor_id, "scv_")
      assert first.changes["comment"] == "auto-kill: new server crash"
      assert first.changes["enabled"] == [true, false]

      # the audit keeps the resolved rule's old and new rollout, also when rule_id was omitted
      half = Enum.find(entries, &(&1.changes["comment"] == "half back"))

      assert [[%{"rollout" => 25_000}], [%{"id" => "r1", "rollout" => 12_500}]] =
               half.changes["rules"]

      {:ok, revs} = Store.revisions(env, "beta")
      assert [%{comment: "default", actor_kind: "script"} | _] = revs

      assert Enum.map(revs, & &1.comment) |> Enum.take(4) == [
               "default",
               "half back",
               "ramp",
               "auto-kill: new server crash"
             ]

      # a protected environment refuses script changes until approvals exist; a request fires the
      # approval.requested webhook (an Oban job)
      opts = Ket.Jobs.options(false, Ket.Application.jobs())
      start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
      e = Tenancy.get_environment(env)

      {:ok, _} =
        Tenancy.update_environment(e, %{settings: %{"require_approval" => ["flags:write"]}})

      assert {403, _, %{"details" => %{"reason" => "approval_required"}}} =
               op(sock, w, "flags.set_state", kill)

      # a gated Op stores the script's call as an approval request
      assert {403, _,
              %{
                "code" => "forbidden_capability",
                "details" => %{"reason" => "approval_required", "approval_request" => %{}}
              }} =
               op(sock, w, "flags.set_rollout_plan", %{
                 key: "beta",
                 rule_id: "r1",
                 plan: %{mode: "steps", steps: [%{rollout: 100_000}]}
               })

      # a member (or an sk) uses the same Op without allow_script_control or approval checks
      {:ok, _} = Store.update(env, "beta", %{allow_script_control: false}, sys)
      api = %Ket.Actor{kind: :system, id: "system", org_id: org}

      assert {:ok, %{enabled: false}} =
               Ket.Ops.run("flags.set_state", api, %{
                 env_id: env,
                 key: "beta",
                 enabled: false,
                 comment: "ops"
               })
    end

    test "flags.get_override reads the user's override with flags:read", %{
      sock: sock,
      inv: inv,
      env: env
    } do
      w = inv.(["flags:write"], app_user: "alice")
      r = inv.(["flags:read"], [])
      alice = Ket.ID.derive_user(env, :app_user, "alice")

      assert {200, _, %{"data" => %{"override" => nil}}} =
               op(sock, r, "flags.get_override", %{key: "beta", user: alice})

      assert {200, _, _} =
               op(sock, w, "flags.override", %{key: "beta", user: alice, variant: "on"})

      assert {200, _, %{"data" => %{"override" => %{"variant" => "on", "expiresAt" => nil}}}} =
               op(sock, r, "flags.get_override", %{key: "beta", user: %{app_id: "alice"}})

      assert {400, _, _} = op(sock, r, "flags.get_override", %{key: "beta"})

      assert {403, _, _} =
               op(sock, inv.([], []), "flags.get_override", %{key: "beta", user: alice})
    end

    test "read Ops are bridge ops: flags.list, computed.list, groups.list_types", %{
      sock: sock,
      inv: inv
    } do
      r = inv.(["flags:read", "computed:read", "users:read"], [])

      assert {200, _, %{"data" => %{"flags" => [%{"key" => "beta"}]}}} =
               op(sock, r, "flags.list", %{})

      assert {200, _, %{"data" => %{"definitions" => []}}} = op(sock, r, "computed.list", %{})
      assert {200, _, %{"data" => _}} = op(sock, r, "groups.list_types", %{})
      assert {403, _, _} = op(sock, inv.(["flags:read"], []), "computed.list", %{})
    end

    test "rollout plan ops (05 §5.1): set, get, list, pause as the script actor; grants narrow writes",
         %{
           sock: sock,
           inv: inv,
           env: env
         } do
      w = inv.(["flags:write"], [])
      plan = %{mode: "steps", steps: [%{rollout: 2000}, %{after_ms: 3_600_000, rollout: 50_000}]}
      ref = %{key: "beta", rule_id: "$default"}

      # a plan moves what the flag serves: the same allow_script_control gate as flags.set_state
      assert {403, _, %{"details" => %{"reason" => "script_control_disabled"}}} =
               op(sock, w, "flags.set_rollout_plan", Map.put(ref, :plan, plan))

      for o <-
            ~w(flags.advance_rollout flags.pause_rollout flags.resume_rollout flags.cancel_rollout),
          do:
            assert(
              {403, _, %{"details" => %{"reason" => "script_control_disabled"}}} =
                op(sock, w, o, ref),
              o
            )

      sys = %Ket.Actor{kind: :system, id: "system"}
      {:ok, _} = Store.update(env, "beta", %{allow_script_control: true}, sys)

      assert {200, _,
              %{"data" => %{"status" => "active", "current_step" => 1, "rule_id" => "$default"}}} =
               op(sock, w, "flags.set_rollout_plan", %{
                 key: "beta",
                 rule_id: "$default",
                 plan: plan
               })

      assert {200, _, %{"data" => %{"applied_rollout" => 2000}}} =
               op(sock, w, "flags.get_rollout_plan", %{key: "beta", rule_id: "$default"})

      assert {200, _, %{"data" => %{"plans" => [_]}}} =
               op(sock, w, "flags.list_rollout_plans", %{})

      assert {200, _, %{"data" => %{"status" => "paused"}}} =
               op(sock, w, "flags.pause_rollout", %{key: "beta", rule_id: "$default"})

      assert {403, _, _} =
               op(sock, inv.(["flags:read"], []), "flags.resume_rollout", %{
                 key: "beta",
                 rule_id: "$default"
               })

      assert {403, _, %{"details" => %{"capability" => "flags: write"}}} =
               op(
                 sock,
                 inv.(["flags:write"], grants: %{"flags" => "override"}),
                 "flags.resume_rollout",
                 %{
                   key: "beta",
                   rule_id: "$default"
                 }
               )
    end
  end

  # --- users.in_cohort (ClickHouse) --------------------------------------------------------------------------

  describe "users.in_cohort" do
    setup do
      fx = Ket.QueryFixture.setup_db()
      Application.put_env(:ket, Ket.Cohorts, ch: fx.w, database: fx.db, canon_fn: fx.canon)

      on_exit(fn ->
        Application.delete_env(:ket, Ket.Cohorts)
        Ket.QueryFixture.drop(fx)
      end)

      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{project_id: prj.id, slug: "p", name: "P", kind: :production})

      c =
        Repo.insert!(%Ket.Cohorts.Cohort{
          project_id: prj.id,
          name: "power-users",
          kind: :static,
          definition: %{}
        })

      %{fx: fx, prj: prj.id, env: env.id, org: org.id, cohort: c}
    end

    test "a point read of cohort_members by id or name, deleted rows excluded",
         %{sock: sock} = t do
      member = Ket.ID.generate("usr")
      left = Ket.ID.generate("usr")

      uuid = fn id ->
        {:ok, bin} = Ket.ID.decode(id, "usr")
        Ecto.UUID.load!(bin)
      end

      {:ok, cbin} = Ket.ID.decode(t.cohort.id, "coh")
      {:ok, ebin} = Ket.ID.decode(t.env, "env")

      Ket.QueryFixture.exec!(
        t.fx,
        "INSERT INTO #{t.fx.db}.cohort_members (env_id, cohort_id, user_id, version, is_deleted) VALUES " <>
          "({e:UUID}, {c:UUID}, {m:UUID}, 1, 0), ({e:UUID}, {c:UUID}, {l:UUID}, 1, 0), ({e:UUID}, {c:UUID}, {l:UUID}, 2, 1)",
        %{
          "e" => Ecto.UUID.load!(ebin),
          "c" => Ecto.UUID.load!(cbin),
          "m" => uuid.(member),
          "l" => uuid.(left)
        }
      )

      inv =
        invocation(org_id: t.org, project_id: t.prj, env_id: t.env, capabilities: ["users:read"])

      assert {200, _, %{"data" => %{"member" => true}}} =
               op(sock, inv, "users.in_cohort", %{user: member, cohort: t.cohort.id})

      assert {200, _, %{"data" => %{"member" => true}}} =
               op(sock, inv, "users.in_cohort", %{user: member, cohort: "power-users"})

      assert {200, _, %{"data" => %{"member" => false}}} =
               op(sock, inv, "users.in_cohort", %{user: left, cohort: "power-users"})

      assert {404, _, _} = op(sock, inv, "users.in_cohort", %{user: member, cohort: "nope"})
      assert {400, _, _} = op(sock, inv, "users.in_cohort", %{user: "x", cohort: "power-users"})

      # another environment of the same project has no members
      {:ok, other} =
        Tenancy.create_environment(%{project_id: t.prj, slug: "d", name: "D", kind: :development})

      inv2 =
        invocation(
          org_id: t.org,
          project_id: t.prj,
          env_id: other.id,
          capabilities: ["users:read"]
        )

      assert {200, _, %{"data" => %{"member" => false}}} =
               op(sock, inv2, "users.in_cohort", %{user: member, cohort: "power-users"})
    end
  end

  # --- users.* (shard profile) ---------------------------------------------------------------------------------

  describe "users ops" do
    setup do
      %{user: Ket.ID.generate("usr")}
    end

    test "users.get, users.get_props and users.event_count read the shard profile", %{
      sock: sock,
      user: user
    } do
      inv = invocation()
      env = ctx(inv).env_id

      # first call: a miss, the profile loads in the background
      assert {503, _, %{"code" => "unavailable", "detail" => d}} =
               op(sock, inv, "users.get", %{ref: %{id: user}})

      assert d =~ "retry"
      assert_receive {:profile_for, ^env, ^user}

      {200, _, %{"data" => profile}} =
        until(fn -> ok(op(sock, inv, "users.get", %{ref: user})) end)

      assert %{"props" => %{"plan" => "pro"}, "event_counts" => %{"signup" => 3}} = profile

      assert {200, _, %{"data" => %{"props" => %{"plan" => "pro"}}}} =
               op(sock, inv, "users.get_props", %{user: user})

      assert {200, _, %{"data" => %{"count" => 3}}} =
               op(sock, inv, "users.event_count", %{user: user, name: "signup"})

      assert {200, _, %{"data" => %{"count" => 0}}} =
               op(sock, inv, "users.event_count", %{user: user, name: "other"})
    end

    test "an invocation in another environment never sees the first one's cache", %{
      sock: sock,
      user: user
    } do
      prod = invocation()
      staging = invocation()
      assert ctx(prod).env_id != ctx(staging).env_id
      until(fn -> ok(op(sock, prod, "users.get", %{ref: user})) end)
      assert_received {:profile_for, _, ^user}

      # same user id, other env: its own miss and its own fetch for that env
      assert {503, _, %{"detail" => d}} = op(sock, staging, "users.get", %{ref: user})
      assert d =~ "loading"
      staging_env = ctx(staging).env_id
      assert_receive {:profile_for, ^staging_env, ^user}
    end

    test "bad arguments", %{sock: sock, user: user} do
      inv = invocation()
      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "users.get", %{})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(sock, inv, "users.get", %{ref: "not-an-id"})

      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "users.get", %{ref: 5})
      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "users.get_props", %{})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(sock, inv, "users.event_count", %{user: user})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(sock, inv, "users.event_count", %{name: "x"})

      # the customer's id needs identity resolution (#27)
      assert {503, _, %{"code" => "unavailable"}} =
               op(sock, inv, "users.get", %{ref: %{app_id: "u1"}})

      # windowed counts need ClickHouse
      assert {503, _, %{"code" => "unavailable"}} =
               op(sock, inv, "users.event_count", %{user: user, name: "x", since_ms: 1})
    end

    test "they need users:read", %{sock: sock, user: user} do
      inv = invocation(capabilities: ["flags:read"])
      assert {403, _, _} = op(sock, inv, "users.get", %{ref: user})
      assert {403, _, _} = op(sock, inv, "users.get_props", %{user: user})
      assert {403, _, _} = op(sock, inv, "users.event_count", %{user: user, name: "x"})
    end
  end

  defp ok({200, _, _} = r), do: r
  defp ok(_), do: nil

  # --- user.kv.* (Ket.UserKV) ----------------------------------------------------------------------------------

  describe "user.kv" do
    setup %{sock: sock} do
      on_exit(&Shard.flush/0)
      %{inv: invocation(), user: Ket.ID.generate("usr"), sock: sock}
    end

    test "cas, get and incr round trip with the {v, ver} cells", %{sock: s, inv: inv, user: u} do
      assert {200, _, %{"data" => %{"ok" => true, "ver" => v1}}} =
               op(s, inv, "user.kv.cas", %{user: u, key: "k", value: %{a: 1}, idem: "i1"})

      assert {200, _, %{"data" => %{"values" => %{"k" => %{"v" => %{"a" => 1}, "ver" => ^v1}}}}} =
               op(s, inv, "user.kv.get", %{user: u, keys: ["k", "missing"]})

      # stale expect_ver is a result, not an error; null = must not exist
      assert {200, _, %{"data" => %{"ok" => false, "ver" => ^v1}}} =
               op(s, inv, "user.kv.cas", %{
                 user: u,
                 key: "k",
                 value: 2,
                 expect_ver: nil,
                 idem: "i2"
               })

      assert {200, _, %{"data" => %{"ok" => true, "ver" => v2}}} =
               op(s, inv, "user.kv.cas", %{
                 user: u,
                 key: "k",
                 value: 2,
                 expect_ver: v1,
                 idem: "i3"
               })

      assert v2 > v1

      assert {200, _, %{"data" => %{"value" => 5, "ver" => _}}} =
               op(s, inv, "user.kv.incr", %{user: u, key: "n", by: 5, idem: "i4"})

      # a retry with the same idem applies once
      assert {200, _, %{"data" => %{"value" => 5}}} =
               op(s, inv, "user.kv.incr", %{user: u, key: "n", by: 5, idem: "i4"})

      assert {200, _, %{"data" => %{"ok" => true}}} =
               op(s, inv, "user.kv.cas", %{user: u, key: "k", value: nil, idem: "i5"})

      assert {200, _, %{"data" => %{"values" => values}}} =
               op(s, inv, "user.kv.get", %{user: u, keys: ["k"]})

      assert values == %{}
    end

    test "idem must be a short string and is bound to the op and key", %{
      sock: s,
      inv: inv,
      user: u
    } do
      for idem <- [nil, 5, %{a: 1}, "", String.duplicate("x", 129)] do
        assert {400, _, %{"code" => "invalid_input"}} =
                 op(s, inv, "user.kv.cas", %{user: u, key: "k", value: 1, idem: idem})

        assert {400, _, %{"code" => "invalid_input"}} =
                 op(s, inv, "user.kv.incr", %{user: u, key: "n", idem: idem})
      end

      assert {200, _, %{"data" => %{"value" => 1}}} =
               op(s, inv, "user.kv.incr", %{user: u, key: "a", idem: "same"})

      # same idem, another key: a write of its own, not a replay of the first
      assert {200, _, %{"data" => %{"value" => 7}}} =
               op(s, inv, "user.kv.incr", %{user: u, key: "b", by: 7, idem: "same"})

      assert {200, _, %{"data" => %{"values" => %{"a" => %{"v" => 1}, "b" => %{"v" => 7}}}}} =
               op(s, inv, "user.kv.get", %{user: u, keys: ["a", "b"]})
    end

    test "reserved keys, bad users and app_id are rejected", %{sock: s, inv: inv, user: u} do
      assert {400, _, %{"code" => "invalid_input"}} =
               op(s, inv, "user.kv.cas", %{user: u, key: "$flags.x", value: 1, idem: "i"})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(s, inv, "user.kv.incr", %{user: u, key: "$n", idem: "i"})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(s, inv, "user.kv.get", %{user: "nope", keys: ["k"]})

      assert {503, _, %{"code" => "unavailable"}} =
               op(s, inv, "user.kv.get", %{user: %{app_id: "a1"}, keys: ["k"]})

      assert {403, _, _} =
               op(s, invocation(capabilities: ["kv:read"]), "user.kv.cas", %{
                 user: u,
                 key: "k",
                 value: 1,
                 idem: "i"
               })
    end
  end

  # --- computed.* (Ket.Computed) -------------------------------------------------------------------------------

  describe "computed" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{project_id: prj.id, slug: "p", name: "P", kind: :production})

      inv = fn caps ->
        invocation(org_id: org.id, project_id: prj.id, env_id: env.id, capabilities: caps)
      end

      %{inv: inv.(["computed:write"]), read_only: inv.(["computed:read"]), env: env.id}
    end

    test "set, get and delete round trip, global and per user", %{sock: s, inv: inv, env: env} do
      assert {200, _, %{"data" => %{"version" => 1}}} =
               op(s, inv, "computed.set", %{key: "g", value: %{n: 1}, ttl_ms: 60_000})

      assert {200, _, %{"data" => %{"value" => %{"n" => 1}, "version" => 1}}} =
               op(s, inv, "computed.get", %{key: "g"})

      # {app_id} is the derived usr_ id: the same value as the id form
      user = Ket.ID.derive_user(env, :app_user, "alice")

      assert {200, _, %{"data" => %{"version" => 1}}} =
               op(s, inv, "computed.set", %{
                 key: "u",
                 user: %{app_id: "alice"},
                 value: 7,
                 public: true
               })

      assert {200, _, %{"data" => %{"value" => 7}}} =
               op(s, inv, "computed.get", %{key: "u", user: user})

      assert %{visibility: :public, scope: :user} = Ket.Computed.definition(env, "u")
      assert [%{computed_by: "scv_" <> _}, _] = Repo.all(Ket.Computed.Value)

      assert {200, _, %{"data" => %{"deleted" => true}}} =
               op(s, inv, "computed.delete", %{key: "u", user: %{app_id: "alice"}})

      assert {200, _, %{"data" => data}} = op(s, inv, "computed.get", %{key: "u", user: user})
      assert data == %{}

      assert {200, _, %{"data" => %{"deleted" => false}}} =
               op(s, inv, "computed.delete", %{key: "u", user: user})
    end

    test "capabilities and bad input", %{sock: s, read_only: ro, inv: inv} do
      assert {200, _, %{"data" => %{}}} = op(s, ro, "computed.get", %{key: "g"})
      assert {403, _, _} = op(s, ro, "computed.set", %{key: "g", value: 1})
      assert {403, _, _} = op(s, ro, "computed.delete", %{key: "g"})

      assert {400, _, %{"code" => "invalid_input"}} = op(s, inv, "computed.set", %{value: 1})
      # a missing value is an error, never a silent null
      assert {400, _, %{"code" => "invalid_input"}} = op(s, inv, "computed.set", %{key: "g"})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(s, inv, "computed.set", %{key: "a/b", value: 1})

      assert {400, _, %{"code" => "invalid_input"}} =
               op(s, inv, "computed.get", %{key: "g", user: "nope"})

      assert {200, _, _} = op(s, inv, "computed.set", %{key: "g", value: 1})

      assert {400, _, %{"details" => %{"reason" => "scope_mismatch"}}} =
               op(s, inv, "computed.set", %{key: "g", value: 1, user: %{app_id: "a"}})
    end
  end

  # --- log.flush / invocation.complete -------------------------------------------------------------------------

  test "log.flush logs bounded lines; bad args are invalid_input", %{sock: sock} do
    inv = invocation(capabilities: [])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        lines = [
          %{ts: 1, lvl: "warn", msg: "hello"},
          %{ts: 2, lvl: "error", msg: String.duplicate("y", 10_000)},
          "junk"
        ]

        assert {200, _, %{"ok" => true, "data" => %{}}} =
                 op(sock, inv, "log.flush", %{lines: lines})
      end)

    # the long line is cut
    assert log =~ ~r/script inv_\w+: hello/
    refute log =~ String.duplicate("y", 5_000)
    assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "log.flush", %{lines: "x"})
    assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "log.flush", %{})
  end

  test "invocation.complete emits telemetry and logs late errors", %{sock: sock} do
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :invocation, :complete],
      fn _, m, meta, _ -> send(me, {:complete, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    inv = invocation(capabilities: [])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        args = %{
          logs: [%{ts: 1, lvl: "error", msg: "late"}],
          errors: [%{name: "TypeError", message: "boom"}],
          bridge: %{calls: 4, us: 900}
        }

        assert {200, _, %{"ok" => true}} = op(sock, inv, "invocation.complete", args)
      end)

    assert log =~ "TypeError: boom"
    assert_receive {:complete, %{calls: 4, us: 900, logs: 1, errors: 1}, %{inv: ^inv}}
    # junk is tolerated and bounded
    assert {200, _, _} = op(sock, inv, "invocation.complete", %{logs: 5, errors: "x", bridge: []})
  end

  # --- fine-grained grants (03 §9.4, #53) ----------------------------------------------------------------------

  describe "grants" do
    test "the approved manifest narrows the coarse permission on every call", %{sock: sock} do
      caps = ~w(events:write flags:write ai:write jobs:write offers:write messaging:send)

      inv =
        invocation(
          capabilities: caps,
          grants: %{"events" => ["signup"], "flags" => "override", "ai" => ["decide"]}
        )

      # events.trigger: only the granted names (the handler would run for "signup")
      assert {403, _,
              %{"code" => "forbidden_capability", "details" => %{"capability" => "events: churn"}}} =
               op(sock, inv, "events.trigger", %{"name" => "churn"})

      # flags: override allows flags.override, not flags.set_state
      assert {403, _, %{"details" => %{"capability" => "flags: write"}}} =
               op(sock, inv, "flags.set_state", %{})

      # ai: decide only; jobs/offers/journeys/messaging not granted at all
      assert {403, _, %{"details" => %{"capability" => "ai: complete"}}} =
               op(sock, inv, "ai.complete", %{})

      # past the grant check: smartDecide itself (#76) refuses the empty input
      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "ai.smart_decide", %{})

      for name <- ~w(jobs.enqueue offers.grant journeys.enroll messages.send),
          do: assert({403, _, %{"code" => "forbidden_capability"}} = op(sock, inv, name, %{}))

      # without grants in the context only the coarse permission applies
      assert {400, _, %{"code" => "invalid_input"}} =
               op(sock, invocation(capabilities: caps), "flags.set_state", %{})

      # and the coarse permission is still checked first
      assert {403, _, _} =
               op(
                 sock,
                 invocation(capabilities: [], grants: %{"ai" => ["decide"]}),
                 "ai.smart_decide",
                 %{}
               )
    end

    test "events: \"*\" allows every name; a granted name passes to the handler", %{sock: sock} do
      for grants <- [%{"events" => "*"}, %{"events" => ["churn"]}] do
        inv = invocation(capabilities: ["events:write"], grants: grants, depth: 3)
        # past the grant check: the handler's own loop protection answers
        assert {403, _, %{"details" => %{"reason" => "depth"}}} =
                 op(sock, inv, "events.trigger", %{"name" => "churn"})
      end
    end

    test "capabilities(\"all\") passes the grants; the hook variant's allowlist still denies", %{
      sock: sock
    } do
      all = %{"all" => true}
      {:ok, f} = HookCatalog.family("ai.onRequest.initialPickModel")
      sync = HookCatalog.variant(f, :sync)
      refute "flags.set_state" in sync.ops_allowed

      inv = invocation(capabilities: Capabilities.grants(all), grants: all)
      # past the coarse and the grant check: the handlers answer the empty input
      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "flags.set_state", %{})
      assert {400, _, %{"code" => "invalid_input"}} = op(sock, inv, "ai.smart_decide", %{})

      in_request =
        invocation(
          hook: "ai.onRequest.initialPickModel",
          capabilities: Capabilities.grants(all),
          grants: all,
          ops_allowed: sync.ops_allowed
        )

      assert {403, _, %{"code" => "forbidden_capability", "detail" => d}} =
               op(sock, in_request, "flags.set_state", %{})

      assert d =~ "not available in ai.onRequest.initialPickModel"
    end

    test "connector grants: per name from the manifest, else from the capability list" do
      alias Ket.Scripts.Bridge.Grants
      g = %{grants: %{"connectors" => %{"main" => "write", "ro" => "read"}}}
      assert Grants.connector(g, "main") == {:ok, :prefer_write}
      assert Grants.connector(g, "ro") == {:ok, :read}
      assert {:error, %Ket.Error{code: :forbidden}} = Grants.connector(g, "other")
      # atoms work too (a manifest built in code)
      assert Grants.connector(%{grants: %{connectors: %{main: "read"}}}, "main") == {:ok, :read}

      assert Grants.connector(%{capabilities: ["appdb:main:read"]}, "main") == {:ok, :read}
      assert Grants.connector(%{capabilities: ["connectors:write"]}, "x") == {:ok, :prefer_write}
      assert {:error, _} = Grants.connector(%{capabilities: ["kv:read"]}, "x")
    end
  end

  # --- config.get (03 §4.3, #53) -------------------------------------------------------------------------------

  test "config.get answers the invocation environment's snapshot", %{sock: sock} do
    {:ok, org} = Ket.Tenancy.create_org(%{slug: "cfg", name: "Cfg"})
    {:ok, p} = Ket.Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Ket.Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "prod",
        kind: :production
      })

    {:ok, _} =
      Ket.ConfigVars.create(
        %{org_id: org.id, project_id: p.id},
        %{key: "limit", type: "number", default: 5, values: %{env.id => 7}},
        "test"
      )

    inv = invocation(env_id: env.id, project_id: p.id, org_id: org.id, capabilities: [])

    assert {200, _, %{"data" => %{"v" => v, "vars" => %{"limit" => 7}}}} =
             op(sock, inv, "config.get", %{"v" => 1})

    assert v == Ket.Tenancy.get_environment(env.id).config_version
  end

  # --- batch ---------------------------------------------------------------------------------------------------

  describe "batch" do
    test "results keep order, errors are per op", %{sock: sock} do
      inv = invocation(capabilities: ["kv:write"])

      ops = [
        %{op: "test.echo", args: %{n: 1}},
        %{op: "config.get", args: %{}},
        %{op: "nope.nothing"},
        %{op: "users.get", args: %{ref: "usr_x"}},
        %{op: "test.fail"},
        %{op: "test.echo", args: %{n: 2}},
        %{op: "Bad", args: %{}},
        %{op: "batch", args: %{}},
        "junk"
      ]

      assert {200, _, %{"results" => results}} = post(sock, "/bridge/v1/batch", inv, %{ops: ops})

      assert [
               %{"ok" => true, "data" => %{"args" => %{"n" => 1}}},
               %{"ok" => true, "data" => %{"v" => 0, "vars" => %{}, "models" => []}},
               %{"ok" => false, "error" => %{"code" => "not_found"}},
               %{"ok" => false, "error" => %{"code" => "forbidden_capability"}},
               %{"ok" => false, "error" => %{"code" => "conflict", "details" => %{"key" => "k"}}},
               %{"ok" => true, "data" => %{"args" => %{"n" => 2}}},
               %{"ok" => false, "error" => %{"code" => "invalid_input"}},
               %{"ok" => false, "error" => %{"code" => "invalid_input"}},
               %{"ok" => false, "error" => %{"code" => "invalid_input"}}
             ] = results
    end

    test "2 to 32 ops", %{sock: sock} do
      inv = invocation(max_calls: 1000)
      one = %{op: "test.echo"}

      assert {400, _, %{"code" => "invalid_input"}} =
               post(sock, "/bridge/v1/batch", inv, %{ops: [one]})

      assert {400, _, %{"code" => "invalid_input"}} =
               post(sock, "/bridge/v1/batch", inv, %{ops: List.duplicate(one, 33)})

      assert {400, _, %{"code" => "invalid_input"}} = post(sock, "/bridge/v1/batch", inv, %{})

      assert {200, _, %{"results" => r}} =
               post(sock, "/bridge/v1/batch", inv, %{ops: List.duplicate(one, 32)})

      assert length(r) == 32

      assert {200, _, %{"results" => [_, _]}} =
               post(sock, "/bridge/v1/batch", inv, %{ops: [one, one]})
    end

    test "every op counts against the call cap", %{sock: sock} do
      inv = invocation(max_calls: 2)
      ops = List.duplicate(%{op: "test.echo"}, 3)

      assert {200, _,
              %{
                "results" => [
                  %{"ok" => true},
                  %{"ok" => true},
                  %{"error" => %{"code" => "quota_exceeded"}}
                ]
              }} = post(sock, "/bridge/v1/batch", inv, %{ops: ops})
    end

    test "every op of a batch keeps the request id", %{sock: sock} do
      ops = [%{op: "test.echo"}, %{op: "test.echo"}]

      assert {200, _,
              %{
                "results" => [
                  %{"data" => %{"request_id" => "req-1"}},
                  %{"data" => %{"request_id" => "req-1"}}
                ]
              }} =
               post(sock, "/bridge/v1/batch", invocation(), %{ops: ops}, [
                 {"x-request-id", "req-1"}
               ])
    end

    test "a batch of an ended invocation is rejected as a whole", %{sock: sock} do
      assert {403, _, %{"code" => "forbidden_capability"}} =
               post(sock, "/bridge/v1/batch", "inv_nope", %{ops: [%{op: "a.b"}, %{op: "a.b"}]})
    end
  end

  # --- registered Ops as the script actor ----------------------------------------------------------------------

  describe "registered Ops" do
    setup do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, project} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
      {:ok, other} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "Other"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: project.id,
          slug: "prod",
          name: "Prod",
          kind: :production
        })

      %{org: org, project: project, other: other, env: env}
    end

    defp scripted(%{org: org, project: project, env: env}, caps) do
      invocation(org_id: org.id, project_id: project.id, env_id: env.id, capabilities: caps)
    end

    test "run through Ket.Ops with the script actor; the project is the invocation's",
         %{sock: sock, other: other} = t do
      inv = scripted(t, ["flags:read"])
      # the script's own project_id is overridden
      assert {200, _, %{"data" => %{"valid" => true}}} =
               op(sock, inv, "test.validate", %{expression: "true", project_id: other.id})

      # Op input errors come back as invalid_input with details
      assert {400, _, %{"code" => "invalid_input", "details" => %{"errors" => _}}} =
               op(sock, inv, "test.validate", %{expression: 5})
    end

    test "Authz decides: a capability the Op does not need is forbidden", %{sock: sock} = t do
      inv = scripted(t, ["users:read"])

      assert {403, _, %{"code" => "forbidden_capability"}} =
               op(sock, inv, "test.denied", %{expression: "true"})
    end

    test "a capability standing for an Op permission runs the Op for that call only",
         %{sock: sock} = t do
      inv = scripted(t, ["users:read"])

      assert {200, _, %{"data" => %{"valid" => true}}} =
               op(sock, inv, "test.standin", %{expression: "true"})

      assert {403, _, _} = op(sock, inv, "test.denied", %{expression: "true"})
    end

    test "the actor is a script bound to its environment",
         %{project: project, env: env, org: org, other: other} = t do
      inv = scripted(t, ["flags:write"])
      {:ok, call} = Bridge.Dispatch.authorize(inv)
      actor = Bridge.Dispatch.actor(Map.put(call, :on_behalf_of, "mem_1"))

      assert %Ket.Actor{
               kind: :script,
               scopes: ["flags:write"],
               env_ids: [env_id],
               on_behalf_of: "mem_1"
             } = actor

      assert env_id == env.id

      scope = %{org_id: org.id, project_id: project.id, env_id: env.id}
      assert Ket.Authz.can?(actor, "flags:write", scope)
      assert Ket.Authz.can?(actor, "flags:read", scope)
      refute Ket.Authz.can?(actor, "flags:delete", scope)
      refute Ket.Authz.can?(actor, "users:read", scope)
      # another project, or the project-admin surface, is out of reach
      refute Ket.Authz.can?(actor, "flags:write", %{org_id: org.id, project_id: other.id})
      refute Ket.Authz.can?(%{actor | scopes: ["projects:write"]}, "projects:write", scope)
      refute Ket.Authz.can?(%{actor | scopes: :all}, "flags:write", scope)
      # specials never reach a script, even when a broad capability covers them
      admin = %{actor | scopes: ["scripts:admin", "data:export"]}
      assert Ket.Authz.can?(admin, "scripts:write", scope)
      refute Ket.Authz.can?(admin, "scripts:grant", scope)
      refute Ket.Authz.can?(admin, "data:export", scope)
    end
  end

  # --- bundles -------------------------------------------------------------------------------------------------

  test "bundles are served from the registry, 404 when unknown", %{sock: sock} do
    key = "scv_a:0123456789ab:00000001"
    bundle = %{mainModule: "main.js", modules: %{"main.js" => "export default {}"}}
    Bridge.put_bundle(key, bundle)

    get = fn path ->
      {:ok, r} =
        Finch.build(:get, "http://bridge" <> path, [], nil, unix_socket: sock)
        |> Finch.request(__MODULE__.Finch)

      {r.status, Jason.decode!(r.body)}
    end

    assert {200, %{"mainModule" => "main.js", "modules" => %{"main.js" => _}}} =
             get.("/bridge/v1/bundle/" <> URI.encode_www_form(key))

    assert {404, %{"code" => "not_found"}} = get.("/bridge/v1/bundle/scv_zzz")
    assert {404, _} = get.("/bridge/v1/other")
  end
end
