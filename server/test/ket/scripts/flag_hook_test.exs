defmodule Ket.Scripts.FlagHookTest do
  # 05 §4.4 step 9 / 03 §6.2 `flags.evaluate:<key>` end to end: /f/v1/evaluate, OFREP, the flags.evaluate and
  # flags.explain Ops and the bridge op, through the real dispatch and runtime against a stand-in workerd on a unix
  # socket (a handler's behaviour comes from its version key `scv_<mode>:<tag>`). Fail-open on timeout, error and
  # invalid results, the 60 s decision cache, the per-request budget and `.background`. Shares the node's caches:
  # not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Fixtures.UserToken
  alias Ket.Flags.Snapshot
  alias Ket.Flags.Store
  alias Ket.Ingest.RateLimit
  alias Ket.Scripts.{Bridge, Dispatch, FlagHook, Runtime}
  alias Ket.Scripts.Bridge.Handlers

  defmodule Standin do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(%{method: "GET"} = conn, _), do: send_resp(conn, 200, ~s({"boot":"boot"}))

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      ctx = Jason.decode!(body)["ctx"]
      [key] = get_req_header(conn, "ket-version-key")
      [hook] = get_req_header(conn, "ket-hook")
      [deadline] = get_req_header(conn, "ket-deadline-ms")
      test = Application.fetch_env!(:ket, :flag_hook_test_pid)
      send(test, {:invoked, hook, key, ctx})
      send(test, {:deadline, hook, String.to_integer(deadline)})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      reply(conn, mode, String.to_integer(deadline))
    end

    # the host answers 504 at the deadline
    defp reply(conn, "slow", ms) do
      receive do
      after
        ms -> send_resp(conn, 504, "")
      end
    end

    defp reply(conn, "throw", _ms), do: json(conn, %{error: %{name: "Error", message: "boom"}})
    defp reply(conn, "c", _ms), do: json(conn, %{result: "c"})
    defp reply(conn, "objc", _ms), do: json(conn, %{result: %{variant: "c"}})
    defp reply(conn, "a", _ms), do: json(conn, %{result: "a"})
    defp reply(conn, "unknown", _ms), do: json(conn, %{result: "zzz"})
    defp reply(conn, "number", _ms), do: json(conn, %{result: 7})
    defp reply(conn, "nil", _ms), do: json(conn, %{result: nil})

    defp json(conn, map),
      do: send_resp(conn, 200, Jason.encode!(Map.merge(%{effects: [], logs: []}, map)))
  end

  @sys %Actor{kind: :system}

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-fh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})
    Application.put_env(:ket, :flag_hook_test_pid, self())
    :ets.delete_all_objects(RateLimit.table())
    FlagHook.clear()

    on_exit(fn ->
      File.rm_rf(dir)
      Application.delete_env(:ket, :flag_hook_test_pid)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    # every flag serves "b" by its rules and runs the hook of its key; `plain` has no hook_enabled
    for {key, hook?} <- [{"x", true}, {"y", true}, {"z", true}, {"plain", false}] do
      {:ok, _} =
        Store.create(
          prj.id,
          %{
            key: key,
            name: key,
            value_type: "string",
            client_visible: true,
            variants: [
              %{key: "a", value: "A"},
              %{key: "b", value: "B"},
              %{key: "c", value: "C"}
            ]
          },
          @sys
        )

      {:ok, _} = Store.toggle(env.id, key, true, @sys)

      {:ok, _} =
        Store.update(
          env.id,
          key,
          %{default_serve: %{"variant" => "b"}, hook_enabled: hook?},
          @sys
        )
    end

    c = %{env: env.id, env_struct: env, prj: prj.id, pk: pk, sk: sk}

    # warms the runtime's connection and code paths, so no test's first call is a cold outlier (its p50 would make
    # Dispatch reject the next call of that deployment, 03 §6.2 rule 6)
    install!(c, %{"flags.evaluate:warm" => [h("warm", "scv_c:0")]})
    {:ok, _} = Dispatch.run(env.id, "flags.evaluate:warm", fn -> %{} end, trigger_id: "warm")
    install!(c, %{})
    flush()
    c
  end

  # one deployment per version key: a cold first call's p50 must not reject the next (03 §6.2 rule 6); 50 ms (the
  # family max) keeps a loaded test machine from timing out; the deadline test checks the 20 ms default
  defp h(script, key, extra \\ %{}) do
    Map.merge(
      %{
        script: script,
        script_id: "scr_" <> script,
        priority: 0,
        timeout_ms: 50,
        stable: %{
          deployment_id: "dpl_" <> script <> "_" <> key,
          version_key: key,
          scv_id: "scv_" <> script,
          capabilities: []
        }
      },
      extra
    )
  end

  defp install!(c, hooks) do
    :ok =
      Dispatch.install(c.env, %{
        version: System.unique_integer([:positive, :monotonic]),
        project_id: c.prj,
        org_id: "org_t",
        hooks: hooks
      })
  end

  defp call(method, path, key, headers, body) do
    headers = if key, do: [{"authorization", "Bearer " <> key} | headers], else: headers

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp flags(_c, key, user, opts \\ []) do
    body = %{context: %{"user" => %{"appId" => user}}, keys: opts[:keys] || ["x"]}
    conn = call(:post, "/f/v1/evaluate", key, opts[:headers] || [], Jason.encode!(body))
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)["flags"]
  end

  defp sk_x(c, user \\ "alice"), do: flags(c, c.sk, user)["x"]

  defp flush do
    receive do
      {:invoked, _, _, _} -> flush()
      {:deadline, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp telemetry do
    me = self()
    id = "flag-hook-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:ket, :flags, :hook],
      fn _, _, meta, _ -> send(me, {:hook_outcome, meta.key, meta.outcome}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "a returned variant replaces the rules' result; the ctx carries the flag, result, props and user",
       c do
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    assert %{
             "value" => "C",
             "variant" => "c",
             "reason" => "TARGETING_MATCH",
             "reasonDetail" => "HOOK"
           } =
             x = sk_x(c)

    refute Map.has_key?(x, "ruleId")
    assert_received {:invoked, "flags.evaluate:x", "scv_c:1", ctx}

    assert %{
             "flag" => %{"key" => "x", "variants" => variants},
             "result" => %{"variant" => "b", "reason" => "DEFAULT"},
             "props" => %{},
             "client" => nil,
             "user" => %{"appId" => "alice", "verified" => true, "id" => "usr_" <> _},
             "context" => context
           } = ctx

    assert Enum.map(variants, & &1["key"]) == ~w(a b c)
    refute Map.has_key?(context, "user")

    # {"variant": key} works too
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_objc:1")]})
    assert %{"variant" => "c", "reasonDetail" => "HOOK"} = sk_x(c, "bob")
  end

  test "fail-open: a timeout, an error, an unknown variant or a non-string keep the rules' result",
       c do
    telemetry()

    # one deployment per mode: a slow one's p50 must not reject the next (03 §6.2 rule 6)
    for {mode, outcome} <- [
          {"slow", :failed},
          {"throw", :failed},
          {"unknown", :keep},
          {"number", :failed}
        ] do
      install!(c, %{"flags.evaluate:x" => [h("s-" <> mode, "scv_#{mode}:1")]})
      assert %{"variant" => "b", "reason" => "DEFAULT"} = x = sk_x(c, "u-" <> mode)
      refute Map.has_key?(x, "reasonDetail")
      assert_received {:invoked, "flags.evaluate:x", _, _}
      assert_received {:hook_outcome, "x", ^outcome}
    end
  end

  test "the first handler with a defined result wins; undefined falls through to the next", c do
    install!(c, %{
      "flags.evaluate:x" => [h("first", "scv_nil:1"), h("second", "scv_a:2", %{priority: 1})]
    })

    assert %{"variant" => "a", "reasonDetail" => "HOOK"} = sk_x(c)
    assert_received {:invoked, _, "scv_nil:1", _}
    assert_received {:invoked, _, "scv_a:2", _}
  end

  test "decisions are cached per user for the handler registry version; failures are not", c do
    telemetry()
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    assert %{"variant" => "c"} = sk_x(c)
    assert_received {:invoked, _, _, _}
    assert %{"variant" => "c", "reasonDetail" => "HOOK"} = sk_x(c)
    refute_received {:invoked, _, _, _}
    assert_received {:hook_outcome, "x", :hook}
    assert_received {:hook_outcome, "x", :cached}

    # another user is another decision
    sk_x(c, "bob")
    assert_received {:invoked, _, _, _}

    # a deploy (new registry version) invalidates
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_a:2")]})
    assert %{"variant" => "a"} = sk_x(c)
    assert_received {:invoked, _, "scv_a:2", _}

    # "undefined" is a decision too
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_nil:3")]})
    assert %{"variant" => "b"} = sk_x(c)
    assert %{"variant" => "b"} = sk_x(c)
    assert_received {:invoked, _, "scv_nil:3", _}
    refute_received {:invoked, _, _, _}

    install!(c, %{"flags.evaluate:x" => [h("s", "scv_throw:4")]})
    sk_x(c)
    sk_x(c)
    assert_received {:invoked, _, "scv_throw:4", _}
    assert_received {:invoked, _, "scv_throw:4", _}
  end

  test "the hooks of one request share the budget; a spent budget keeps the rules' result", c do
    telemetry()

    install!(c, %{
      "flags.evaluate:x" => [h("s", "scv_c:1")],
      "flags.evaluate:y" => [h("s", "scv_c:1")]
    })

    # no budget: nothing is invoked
    assert {:ok, _, %{"x" => %{variant: "b"}, "y" => %{variant: "b"}}} =
             Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => "alice"}},
               keys: ["x", "y"],
               hook: FlagHook.fun(c.env, budget_ms: 0)
             )

    refute_received {:invoked, _, _, _}
    assert_received {:hook_outcome, _, :budget}
    assert_received {:hook_outcome, _, :budget}

    # a slow first hook spends a 21 ms budget: the second is not invoked
    install!(c, %{
      "flags.evaluate:x" => [h("s", "scv_slow:1")],
      "flags.evaluate:y" => [h("s", "scv_c:1")]
    })

    {:ok, _, results} =
      Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => "bob"}},
        keys: ["x", "y"],
        hook: FlagHook.fun(c.env, budget_ms: 21)
      )

    assert results["x"].variant == "b" and results["y"].variant == "b"
    assert_received {:hook_outcome, "x", :failed}
    assert_received {:hook_outcome, "y", :budget}
    assert_received {:invoked, "flags.evaluate:x", _, _}
    refute_received {:invoked, "flags.evaluate:y", _, _}
  end

  test "the deadline: the family default 20 ms, hook({timeoutMs}) up to 50 ms", c do
    install!(c, %{
      "flags.evaluate:x" => [h("s", "scv_slow:1", %{timeout_ms: nil})],
      "flags.evaluate:y" => [h("s", "scv_slow:2", %{timeout_ms: 45})],
      "flags.evaluate:z" => [h("s", "scv_slow:3", %{timeout_ms: 500})]
    })

    for {k, want} <- [{"x", 20}, {"y", 45}, {"z", 50}] do
      {:ok, _, %{^k => %{variant: "b"}}} =
        Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => "u-" <> k}},
          keys: [k],
          hook: FlagHook.fun(c.env, budget_ms: 1_000)
        )

      hook = "flags.evaluate:" <> k
      # the runtime sends what is left of the deadline when it invokes
      assert_received {:deadline, ^hook, ms}
      assert ms <= want and ms > want - 10, "#{k}: #{ms} ms"
    end

    # the request budget caps it: 30 ms left of the budget, 30 ms at most for the handler (a fresh deployment: the
    # slow one's p50 would reject it)
    install!(c, %{"flags.evaluate:z" => [h("cap", "scv_slow:4", %{timeout_ms: 500})]})

    {:ok, _, _} =
      Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => "u-cap"}},
        keys: ["z"],
        hook: FlagHook.fun(c.env, budget_ms: 30)
      )

    assert_received {:deadline, "flags.evaluate:z", ms}
    assert ms <= 30
  end

  test ".background observes the final result; its return value is ignored", c do
    install!(c, %{
      "flags.evaluate:x" => [h("s", "scv_c:1")],
      "flags.evaluate.background:x" => [h("obs", "scv_a:2")],
      "flags.evaluate.background:y" => [h("obs", "scv_a:3")]
    })

    flags = flags(c, c.sk, "alice", keys: ["x", "y"])
    assert %{"x" => %{"variant" => "c"}, "y" => %{"variant" => "b"}} = flags

    assert_receive {:invoked, "flags.evaluate.background:x", "scv_a:2", ctx}, 2_000
    assert %{"result" => %{"variant" => "c", "reasonDetail" => "HOOK"}} = ctx
    assert_receive {:invoked, "flags.evaluate.background:y", "scv_a:3", ctx}, 2_000
    assert %{"result" => %{"variant" => "b", "reason" => "DEFAULT"}} = ctx

    # a cached decision still notifies the observer
    flush()
    flags(c, c.sk, "alice", keys: ["x"])
    assert_receive {:invoked, "flags.evaluate.background:x", _, _}, 2_000
    refute_received {:invoked, "flags.evaluate:x", _, _}
  end

  test "a flag without hook_enabled never runs its hook", c do
    install!(c, %{"flags.evaluate:plain" => [h("s", "scv_c:1")]})
    assert %{"variant" => "b"} = flags(c, c.sk, "alice", keys: ["plain"])["plain"]
    refute_received {:invoked, _, _, _}
  end

  test "pk callers: an unverified user gets UNVERIFIED without a hook; a verified one gets the hook",
       c do
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    assert %{"reason" => "UNVERIFIED"} = flags(c, c.pk, "alice")["x"]
    refute_received {:invoked, _, _, _}

    headers = [{"ket-user-token", UserToken.mint(c.env_struct, "alice")}]

    assert %{"variant" => "c", "reasonDetail" => "HOOK"} =
             flags(c, c.pk, "alice", headers: headers)["x"]

    assert_received {:invoked, _, _, %{"user" => %{"appId" => "alice"}}}
  end

  test "user.verified is true only for a user token or an sk, not the require_verified_identity opt-out",
       c do
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    headers = [{"ket-user-token", UserToken.mint(c.env_struct, "alice")}]
    flags(c, c.pk, "alice", headers: headers)
    assert_received {:invoked, _, _, %{"user" => %{"verified" => true}, "context" => ctx}}
    refute Map.has_key?(ctx, "$proven")

    {:ok, _} = Tenancy.set_require_verified_identity(c.env_struct, false)
    assert %{"variant" => "c"} = flags(c, c.pk, "mallory")["x"]
    assert_received {:invoked, _, _, %{"user" => %{"appId" => "mallory", "verified" => false}}}
  end

  test "an attribute bucketing unit is never cached (it is caller-supplied)", c do
    {:ok, _} = Store.update(c.env, "x", %{bucket_by: "attr:ctx.org"}, @sys)
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    body =
      Jason.encode!(%{
        context: %{"user" => %{"appId" => "alice"}, "ctx" => %{"org" => "o1"}},
        keys: ["x"]
      })

    for _ <- 1..2 do
      conn = call(:post, "/f/v1/evaluate", c.sk, [], body)
      assert %{"x" => %{"variant" => "c"}} = Jason.decode!(conn.resp_body)["flags"]
      assert_received {:invoked, "flags.evaluate:x", _, _}
    end
  end

  test "OFREP serves the hooked variant", c do
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})

    conn =
      call(
        :post,
        "/ofrep/v1/evaluate/flags/x",
        c.sk,
        [{"content-type", "application/json"}],
        Jason.encode!(%{context: %{targetingKey: "alice"}})
      )

    assert conn.status == 200, conn.resp_body
    assert %{"value" => "C", "variant" => "c"} = Jason.decode!(conn.resp_body)
  end

  test "the flags.evaluate Op runs hooks unless hooks: false; flags.explain shows the hook step",
       c do
    install!(c, %{
      "flags.evaluate:x" => [h("s", "scv_c:1")],
      "flags.evaluate.background:x" => [h("obs", "scv_a:2")]
    })

    ctx = %{"user" => %{"appId" => "alice"}}

    assert {:ok, %{flags: %{"x" => %{"variant" => "c", "reasonDetail" => "HOOK"}}}} =
             Ops.run("flags.evaluate", @sys, %{
               "env_id" => c.env,
               "context" => ctx,
               "keys" => ["x"]
             })

    assert_receive {:invoked, "flags.evaluate.background:x", _, _}, 2_000
    flush()

    assert {:ok, %{flags: %{"x" => %{"variant" => "b"}}}} =
             Ops.run("flags.evaluate", @sys, %{
               "env_id" => c.env,
               "context" => %{"user" => %{"appId" => "bob"}},
               "keys" => ["x"],
               "hooks" => false
             })

    refute_received {:invoked, _, _, _}

    # explain never reads the cache (alice's decision is cached) and fires no .background
    assert {:ok, %{variant: "c", reason_detail: "HOOK", steps: steps}} =
             Ops.run("flags.explain", @sys, %{
               "env_id" => c.env,
               "key" => "x",
               "app_user_id" => "alice"
             })

    assert List.last(steps) == %{step: "hook", outcome: "match", variant: "c"}
    assert_received {:invoked, "flags.evaluate:x", _, _}
    refute_receive {:invoked, "flags.evaluate.background:x", _, _}, 100

    assert {:ok, %{variant: "b", steps: steps}} =
             Ops.run("flags.explain", @sys, %{
               "env_id" => c.env,
               "key" => "x",
               "app_user_id" => "alice",
               "hooks" => false
             })

    assert List.last(steps) == %{step: "hook", outcome: "skip"}
  end

  test "the bridge op runs the hook, except from inside a flags.evaluate hook", c do
    install!(c, %{"flags.evaluate:x" => [h("s", "scv_c:1")]})
    call = %{env_id: c.env, project_id: c.prj, hook: "events.trigger:signup"}

    assert {:ok, %{"variant" => "c"}} =
             Handlers.flags_evaluate(call, %{"key" => "x", "user" => %{"app_id" => "alice"}})

    assert_received {:invoked, "flags.evaluate:x", _, _}

    assert {:ok, %{"variant" => "b"}} =
             Handlers.flags_evaluate(%{call | hook: "flags.evaluate:x"}, %{
               "key" => "x",
               "user" => %{"app_id" => "bob"}
             })

    refute_received {:invoked, _, _, _}
  end
end
