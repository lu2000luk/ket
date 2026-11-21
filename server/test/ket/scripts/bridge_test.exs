defmodule Ket.Scripts.BridgeTest do
  # Contract tests of the bridge (03 §5): the real listener on a unix socket, HTTP/1.1 like the host speaks it.
  use Ket.RepoCase, async: false

  alias Ket.Scripts.{Bridge, Runtime}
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
      "test.denied" => {"users:read", {:op, "flags.validate_expression"}}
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

      send_resp(conn, 200, ~s({"result":null,"effects":[],"logs":[],"pending":1}))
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
          ~w(kv:write users:write events:write connectors:write computed:write jobs:write ai:write flags:write offers:write messaging:write)
      )

    for name <-
          ~w(config.get users.set_props events.trigger appdb.query net.fetch ext.call jobs.enqueue ai.smart_decide ai.complete secrets.get flags.override flags.set_state offers.grant offers.revoke journeys.enroll),
        do:
          assert(
            {503, _, %{"code" => "unavailable", "detail" => "not available yet: " <> _}} =
              op(sock, inv, name, %{})
          )

    assert {403, _, _} = op(sock, invocation(capabilities: []), "flags.evaluate", %{})
  end

  test "net.fetch takes a raw body without being parsed", %{sock: sock} do
    inv = invocation()

    assert {503, _, %{"code" => "unavailable"}} =
             post(sock, "/bridge/v1/net.fetch", inv, "raw bytes", [
               {"ket-target-url", "https://example.com"}
             ])
  end

  test "net.fetch from utils.fetch (no ket-target-url) is a normal JSON envelope", %{sock: sock} do
    assert {400, _, %{"code" => "invalid_input"}} =
             post(sock, "/bridge/v1/net.fetch", invocation(), "raw bytes", [])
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
               %{"ok" => false, "error" => %{"code" => "unavailable"}},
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
