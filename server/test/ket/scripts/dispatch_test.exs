defmodule Ket.Scripts.DispatchTest do
  # Hook dispatch (03 §6.3) through the real Runtime.invoke, router and bridge context, against a stand-in workerd
  # on a unix socket. A handler's behaviour comes from its version key `scv_<mode>:<tag>`.
  use ExUnit.Case, async: false

  alias Ket.Flags.Hash
  alias Ket.Scripts.{Bridge, Dispatch, Runtime}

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
      deadline = String.to_integer(deadline)
      idem = List.first(get_req_header(conn, "ket-idempotency-key"))
      seen = %{key: key, hook: hook, deadline_ms: deadline, idem: idem}
      send(Application.fetch_env!(:ket, :dispatch_test_pid), {:invoked, seen, self()})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      reply(conn, mode, key, ctx, deadline)
    end

    # the host answers 504 at the deadline
    defp reply(conn, "slow", _key, _ctx, ms) do
      receive do
      after
        ms -> send_resp(conn, 504, "")
      end
    end

    defp reply(conn, "block", key, ctx, ms) do
      receive do
        :release -> reply(conn, "ok", key, ctx, ms)
      end
    end

    defp reply(conn, "throw", _key, _ctx, _ms),
      do: json(conn, %{error: %{name: "Error", message: "boom"}, effects: [], logs: []})

    defp reply(conn, "nil", key, ctx, _ms),
      do: json(conn, %{result: nil, effects: fx(ctx, key), logs: []})

    defp reply(conn, "ok", key, ctx, _ms),
      do: json(conn, %{result: %{k: key, n: ctx["n"]}, effects: fx(ctx, key), logs: []})

    defp fx(ctx, key), do: get_in(ctx, ["fx", key]) || []
    defp json(conn, map), do: send_resp(conn, 200, Jason.encode!(map))
  end

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-dsp-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    # .background bound: 2 × 1 × 1
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

    test = self()
    Application.put_env(:ket, :dispatch_test_pid, test)

    :telemetry.attach(
      "dispatch-test",
      [:ket, :scripts, :dispatch],
      fn _, _, meta, _ -> send(test, {:dispatched, meta}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach("dispatch-test")
      Application.delete_env(:ket, :dispatch_test_pid)
    end)

    %{env: Ket.ID.generate("env")}
  end

  defp h(script, key, extra \\ %{}) do
    Map.merge(
      %{
        script: script,
        script_id: "scr_" <> script,
        priority: 0,
        stable: %{
          deployment_id: "dpl_" <> script,
          version_key: key,
          scv_id: "scv_" <> script,
          capabilities: []
        }
      },
      extra
    )
  end

  defp registry(hooks, version \\ 1),
    do: %{version: version, project_id: "prj_t", org_id: "org_t", hooks: hooks}

  defp install!(env, hooks, version \\ 1),
    do: :ok = Dispatch.install(env, registry(hooks, version))

  test "no handlers: the ctx is never built", %{env: env} do
    no_ctx = fn -> flunk("ctx built") end
    assert Dispatch.run(env, "crash.report", no_ctx, trigger_id: "crs_1") == :none

    install!(env, %{
      "crash.report.background" => [h("a", "scv_ok:a")],
      "events.trigger.background:signup" => [h("b", "scv_ok:b")]
    })

    assert Dispatch.run(env, "crash.report", no_ctx, trigger_id: "crs_1") == :none
    assert Dispatch.subscribed?(env, "signup")
    refute Dispatch.subscribed?(env, "login")
    refute Dispatch.subscribed?(Ket.ID.generate("env"), "signup")
    refute_received {:invoked, _, _}
  end

  test "install rejects unknown hook ids and .background on a sync-only family", %{env: env} do
    for id <- ["crash.nope", "ai.provider.convertRequest.background:acme", "events.trigger"] do
      assert {:error, %{code: :invalid_input}} =
               Dispatch.install(env, registry(%{id => [h("a", "scv_ok:a")]}))
    end

    assert Dispatch.run(env, "crash.nope", fn -> flunk("ctx built") end, trigger_id: "t") == :none
  end

  test "post-ack sync is a task the call site awaits: all handlers, effects, idempotency key", %{
    env: env
  } do
    install!(env, %{
      "crash.report" => [
        h("c", "scv_throw:c", %{priority: 2}),
        h("b", "scv_ok:b", %{priority: 1}),
        h("a", "scv_ok:a")
      ]
    })

    fx = [%{"t" => "crash.set_priority", "v" => 5}]
    ctx = fn -> %{"fx" => %{"scv_ok:a" => fx}} end
    assert %Task{} = task = Dispatch.run(env, "crash.report", ctx, trigger_id: "crs_1")

    # the throwing handler only fails itself: crash.report is "logged"
    assert {:ok, %{results: [%{"k" => "scv_ok:a"}, %{"k" => "scv_ok:b"}], effects: ^fx}} =
             Task.await(task)

    assert_received {:dispatched, %{script: "c", status: :error}}

    for s <- ~w(a b c) do
      idem = Runtime.idempotency_key("crash.report", "crs_1", "dpl_" <> s)
      assert_received {:invoked, %{hook: "crash.report", idem: ^idem, deadline_ms: d}, _}
      assert d <= 5_000 and d > 4_000
    end
  end

  test "request-path sync runs in the caller's process; pick: the first defined result wins", %{
    env: env
  } do
    install!(env, %{
      "computed.compute:price" => [
        h("a", "scv_nil:a"),
        h("b", "scv_ok:b", %{priority: 1}),
        h("c", "scv_ok:c", %{priority: 2})
      ]
    })

    test = self()

    :telemetry.attach(
      "dispatch-pid",
      [:ket, :scripts, :invoke, :start],
      fn _, _, _, _ -> send(test, {:invoke_in, self()}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("dispatch-pid") end)

    assert {:ok, %{results: [%{"k" => "scv_ok:b"}], effects: []}} =
             Dispatch.run(env, "computed.compute:price", fn -> %{} end, trigger_id: "cmp_1")

    assert_received {:invoke_in, ^test}
    assert_received {:invoke_in, ^test}
    refute_received {:invoke_in, _}
    assert_received {:invoked, %{key: "scv_nil:a"}, _}
    assert_received {:invoked, %{key: "scv_ok:b"}, _}
    refute_received {:invoked, _, _}
  end

  test "effect hooks run one after the other, each on the previous handler's view", %{env: env} do
    install!(env, %{
      "events.transform" => [
        h("b", "scv_ok:b", %{priority: 1, timeout_ms: 1_000}),
        h("a", "scv_ok:a", %{timeout_ms: 1_000})
      ]
    })

    fx = fn tag -> [%{"t" => "x", "v" => tag}] end
    # events.transform allows no effects: the stand-in returns none here
    ctx = %{"n" => 0}
    chain = fn ctx, %{"n" => n}, [] -> %{ctx | "n" => n + 1} end

    # events.transform is request-path in the catalog: it runs in the caller
    assert {:ok, %{results: [%{"k" => "scv_ok:a", "n" => 0}, %{"k" => "scv_ok:b", "n" => 1}]}} =
             Dispatch.run(env, "events.transform", fn -> ctx end,
               trigger_id: "batch_1",
               chain: chain
             )

    # an effect outside the closed set fails that handler only (fail-open), the next one still runs
    ctx = %{"n" => 0, "fx" => %{"scv_ok:a" => fx.("a")}}

    assert {:ok, %{results: [%{"k" => "scv_ok:b", "n" => 0}], effects: []}} =
             Dispatch.run(env, "events.transform", fn -> ctx end,
               trigger_id: "batch_2",
               chain: chain
             )

    assert_received {:dispatched, %{script: "a", status: :effect_rejected}}
  end

  test "a sync timeout applies the fail mode; the timeout is the family default bounded by its max",
       %{env: env} do
    install!(env, %{
      "flags.evaluate:beta" => [h("a", "scv_slow:a", %{timeout_ms: 10_000})],
      "computed.compute:price" => [h("b", "scv_slow:b")]
    })

    # fail-open: as if there were no handler
    assert {:ok, %{results: [], effects: []}} =
             Dispatch.run(env, "flags.evaluate:beta", fn -> %{} end, trigger_id: "fev_1")

    assert_received {:invoked, %{deadline_ms: d}, _}
    assert d <= 50
    assert_received {:dispatched, %{script: "a", status: :timeout}}

    # fail-closed
    assert {:error, %Ket.Error{code: :hook_failed, details: %{status: :timeout, script: "b"}}} =
             Dispatch.run(env, "computed.compute:price", fn -> %{} end, trigger_id: "cmp_1")

    assert_received {:invoked, %{deadline_ms: d}, _}
    assert d <= 200 and d > 100
  end

  test "decide handlers get the longer AI deadline", %{env: env} do
    install!(env, %{"ai.onRequest.initialPickModel" => [h("a", "scv_slow:a", %{decide: true})]})

    assert {:ok, %{results: []}} =
             Dispatch.run(env, "ai.onRequest.initialPickModel", fn -> %{} end,
               trigger_id: "air_1"
             )

    assert_received {:invoked, %{deadline_ms: d}, _}
    assert d <= 400 and d > 300
  end

  test "a handler's onError closed applies only where the family allows it", %{env: env} do
    closed = %{fail_mode: :closed}

    install!(env, %{
      "ai.onRequest.beforeSend" => [h("a", "scv_throw:a", closed)],
      "flags.evaluate:beta" => [h("b", "scv_throw:b", closed)]
    })

    assert {:error, %Ket.Error{code: :hook_failed, details: %{status: :error}}} =
             Dispatch.run(env, "ai.onRequest.beforeSend", fn -> %{} end, trigger_id: "air_1")

    assert {:ok, %{results: []}} =
             Dispatch.run(env, "flags.evaluate:beta", fn -> %{} end, trigger_id: "fev_1")
  end

  test ".background is never awaited, runs at most once and applies its effects via the call site",
       %{env: env} do
    install!(env, %{"crash.report.background" => [h("a", "scv_block:a"), h("b", "scv_throw:b")]})
    test = self()
    fx = [%{"t" => "crash.add_tags", "v" => ["x"]}]

    assert :ok =
             Dispatch.run(
               env,
               "crash.report.background",
               fn -> %{"fx" => %{"scv_block:a" => fx}} end,
               trigger_id: "crs_3",
               on_effects: &send(test, {:effects, &1})
             )

    # run returned while handler a is still held by the stand-in
    assert_receive {:invoked, %{key: "scv_block:a", hook: "crash.report.background"}, a}
    assert_receive {:dispatched, %{script: "b", status: :error}}
    refute_received {:effects, _}
    send(a, :release)
    assert_receive {:effects, ^fx}
    assert_receive {:dispatched, %{script: "a", status: :ok}}
    # the failed one is not retried
    assert_received {:invoked, %{key: "scv_throw:b"}, _}
    refute_received {:invoked, _, _}
  end

  test "an effect the .background variant forbids is rejected and not applied", %{env: env} do
    install!(env, %{
      "crash.report.background" => [h("a", "scv_ok:a")],
      "crash.report" => [h("b", "scv_ok:b")]
    })

    test = self()
    skip = [%{"t" => "crash.skip_alerts", "v" => true}]
    ctx = fn -> %{"fx" => %{"scv_ok:a" => skip, "scv_ok:b" => skip}} end

    assert :ok =
             Dispatch.run(env, "crash.report.background", ctx,
               trigger_id: "crs_4",
               on_effects: &send(test, {:effects, &1})
             )

    assert_receive {:dispatched, %{script: "a", status: :effect_rejected}}
    refute_received {:effects, _}

    # the sync variant may skip alerts: it runs before the alert rules
    assert {:ok, %{effects: ^skip}} =
             env |> Dispatch.run("crash.report", ctx, trigger_id: "crs_4") |> Task.await()
  end

  test "durable handlers are not available yet", %{env: env} do
    install!(env, %{
      "crash.report.background" => [h("a", "scv_ok:a", %{durable: true})],
      "users.deleted" => [h("b", "scv_ok:b")]
    })

    assert {:error, %Ket.Error{code: :durable_unavailable}} =
             Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: "t")

    # an always-durable family, plain path included
    assert {:error, %Ket.Error{code: :durable_unavailable}} =
             Dispatch.run(env, "users.deleted", fn -> flunk("ctx built") end, trigger_id: "t")

    refute_received {:dispatched, _}
  end

  test "a full .background supervisor sheds", %{env: env} do
    install!(env, %{"crash.report.background" => [h("a", "scv_block:a")]})
    run = fn t -> Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: t) end
    assert :ok = run.("crs_1")
    assert :ok = run.("crs_2")
    assert_receive {:invoked, _, p1}
    assert_receive {:invoked, _, p2}

    assert :ok = run.("crs_3")
    assert_received {:dispatched, %{status: :shed, trigger_id: "crs_3"}}
    refute_received {:invoked, _, _}

    for p <- [p1, p2], do: send(p, :release)
    assert_receive {:dispatched, %{status: :ok}}
    assert_receive {:dispatched, %{status: :ok}}
  end

  test "load shedding: .background first, then post-ack sync, request-path sync last", %{env: env} do
    install!(env, %{
      "crash.report.background" => [h("a", "scv_ok:a")],
      "crash.report" => [h("b", "scv_ok:b")],
      "computed.compute:x" => [h("c", "scv_ok:c")]
    })

    run = fn hook -> Dispatch.run(env, hook, fn -> %{} end, trigger_id: "t") end
    busy = fn n -> :ets.update_element(:ket_wd_procs, {:default, 0}, {6, n}) end

    # a pool of 64 slots: .background needs more than 16 free, post-ack sync more than 8
    busy.(48)
    assert :ok = run.("crash.report.background")
    assert_received {:dispatched, %{script: "a", status: :shed}}
    assert {:ok, %{results: [_]}} = Task.await(run.("crash.report"))
    assert {:ok, %{results: [_]}} = run.("computed.compute:x")

    busy.(56)
    assert {:ok, %{results: []}} = Task.await(run.("crash.report"))
    assert_received {:dispatched, %{script: "b", status: :shed}}
    assert {:ok, %{results: [_]}} = run.("computed.compute:x")

    busy.(64)

    assert {:error, %{code: :hook_failed, details: %{status: :rejected}}} =
             run.("computed.compute:x")

    # a spent caller budget is rejected without invoking
    busy.(0)

    assert {:error, %{details: %{status: :rejected}}} =
             Dispatch.run(env, "computed.compute:x", fn -> %{} end,
               trigger_id: "t",
               deadline_ms: 1
             )
  end

  test "the canary pick is sticky per user, else per trigger id", %{env: env} do
    canary = %{
      deployment_id: "dpl_can",
      version_key: "scv_ok:canary",
      scv_id: "scv_can",
      capabilities: []
    }

    hooks = fn bp ->
      %{"computed.compute:x" => [h("a", "scv_ok:stable", %{canary: canary, canary_bp: bp})]}
    end

    install!(env, hooks.(5_000))

    pick = fn opts ->
      {:ok, %{results: [%{"k" => k}]}} =
        Dispatch.run(env, "computed.compute:x", fn -> %{} end, opts)

      k
    end

    # 03 §9.5: murmur3(env ‖ script ‖ unit) mod 10000 < rollout_bp
    expect = fn unit ->
      if rem(Hash.murmur3(env <> "scr_a" <> unit), 10_000) < 5_000,
        do: "scv_ok:canary",
        else: "scv_ok:stable"
    end

    users = for i <- 1..40, do: "usr_#{i}"
    picks = for u <- users, do: pick.(trigger_id: "t_" <> u, user: u)
    assert picks == Enum.map(users, expect)
    assert picks == for(u <- users, do: pick.(trigger_id: "other", user: u))
    assert Enum.sort(Enum.uniq(picks)) == ["scv_ok:canary", "scv_ok:stable"]

    triggers = for i <- 1..40, do: "t_#{i}"
    assert Enum.map(triggers, &pick.(trigger_id: &1)) == Enum.map(triggers, expect)

    install!(env, hooks.(0), 2)
    assert Enum.uniq(for u <- users, do: pick.(trigger_id: "t", user: u)) == ["scv_ok:stable"]
    install!(env, hooks.(10_000), 3)
    assert Enum.uniq(for u <- users, do: pick.(trigger_id: "t", user: u)) == ["scv_ok:canary"]
  end

  test "prefilter and sampling skip the invocation and record filtered", %{env: env} do
    install!(env, %{
      "computed.compute:x" => [
        h("a", "scv_ok:a", %{prefilter: &(&1["plan"] == "pro")}),
        h("b", "scv_ok:b", %{priority: 1, sample: 0.0}),
        h("c", "scv_ok:c", %{priority: 2, sample: 1.0})
      ]
    })

    run = fn plan ->
      Dispatch.run(env, "computed.compute:x", fn -> %{"plan" => plan} end, trigger_id: "t")
    end

    assert {:ok, %{results: [%{"k" => "scv_ok:c"}]}} = run.("free")
    assert_received {:dispatched, %{script: "a", status: :filtered}}
    assert_received {:dispatched, %{script: "b", status: :filtered}}
    refute_received {:invoked, %{key: "scv_ok:a"}, _}
    refute_received {:invoked, %{key: "scv_ok:b"}, _}
    assert {:ok, %{results: [%{"k" => "scv_ok:a"}]}} = run.("pro")
  end

  test "the breaker opens after 5 consecutive failures and lets one probe through after 30 s", %{
    env: env
  } do
    install!(env, %{"computed.compute:x" => [h("a", "scv_throw:a")]})
    run = fn -> Dispatch.run(env, "computed.compute:x", fn -> %{} end, trigger_id: "t") end
    key = {"dpl_a", "computed.compute:x"}

    half_open = fn ->
      :ets.update_element(
        :ket_dispatch_breaker,
        key,
        {3, System.monotonic_time(:millisecond) - 1}
      )
    end

    for _ <- 1..5, do: assert({:error, %{details: %{status: :error}}} = run.())
    assert {:error, %{details: %{status: :circuit_open}}} = run.()

    # the probe fails: open again
    half_open.()
    assert {:error, %{details: %{status: :error}}} = run.()
    assert {:error, %{details: %{status: :circuit_open}}} = run.()

    # the same deployment recovers: the probe closes the breaker
    half_open.()
    install!(env, %{"computed.compute:x" => [h("a", "scv_ok:a")]}, 2)
    assert {:ok, _} = run.()
    assert :ets.lookup(:ket_dispatch_breaker, key) == []
  end

  test "a registry swap is atomic under concurrent dispatch", %{env: env} do
    reg = fn v ->
      %{"crash.report" => [h("a", "scv_ok:a#{v}"), h("b", "scv_ok:b#{v}", %{priority: 1})]}
    end

    install!(env, reg.(0), 0)
    swapper = Task.async(fn -> swap(env, reg, 1) end)

    runners =
      for r <- 1..2 do
        Task.async(fn ->
          for i <- 1..25 do
            {:ok, %{results: rs}} =
              env
              |> Dispatch.run("crash.report", fn -> %{} end, trigger_id: "t#{r}-#{i}")
              |> Task.await()

            Enum.map(rs, &String.last(&1["k"]))
          end
        end)
      end

    tags = Enum.flat_map(runners, &Task.await(&1, 30_000))
    send(swapper.pid, :stop)
    assert Task.await(swapper) > 1
    assert length(tags) == 50
    for pair <- tags, do: assert(match?([t, t], pair))
  end

  defp swap(env, reg, v) do
    receive do
      :stop -> v
    after
      0 ->
        install!(env, reg.(rem(v, 2)), v)
        swap(env, reg, v + 1)
    end
  end
end
