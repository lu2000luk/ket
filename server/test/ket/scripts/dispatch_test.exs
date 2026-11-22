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
      inv = List.first(get_req_header(conn, "ket-invocation"))
      seen = %{key: key, hook: hook, deadline_ms: deadline, idem: idem, inv: inv}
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

    # a valid TransformResult carrying the same fields
    defp reply(conn, "tx", key, ctx, _ms),
      do:
        json(conn, %{
          result: %{set: %{"e" => %{k: key, n: ctx["n"]}}},
          effects: fx(ctx, key),
          logs: []
        })

    defp reply(conn, "num", _key, _ctx, _ms), do: json(conn, %{result: 42, effects: [], logs: []})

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
        h("b", "scv_tx:b", %{priority: 1, timeout_ms: 1_000}),
        h("a", "scv_tx:a", %{timeout_ms: 1_000})
      ]
    })

    fx = fn tag -> [%{"t" => "x", "v" => tag}] end
    # events.transform allows no effects: the stand-in returns none here
    ctx = %{"n" => 0}
    chain = fn ctx, %{"set" => %{"e" => %{"n" => n}}}, [] -> %{ctx | "n" => n + 1} end
    r = fn key, n -> %{"set" => %{"e" => %{"k" => key, "n" => n}}} end

    # events.transform is request-path in the catalog: it runs in the caller
    assert {:ok, %{results: [a, b]}} =
             Dispatch.run(env, "events.transform", fn -> ctx end,
               trigger_id: "batch_1",
               chain: chain
             )

    assert {a, b} == {r.("scv_tx:a", 0), r.("scv_tx:b", 1)}

    # an effect outside the closed set fails that handler only (fail-open), the next one still runs
    ctx = %{"n" => 0, "fx" => %{"scv_tx:a" => fx.("a")}}
    expected = r.("scv_tx:b", 0)

    assert {:ok, %{results: [^expected], effects: []}} =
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

    # a decide handler's own timeout_ms up to the decide max (1000 ms), not the family max (500 ms)
    install!(env, %{
      "ai.onRequest.initialPickModel" => [h("a", "scv_ok:a", %{decide: true, timeout_ms: 900})]
    })

    Dispatch.run(env, "ai.onRequest.initialPickModel", fn -> %{} end, trigger_id: "air_2")
    assert_received {:invoked, %{deadline_ms: d}, _}
    assert d <= 900 and d > 500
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
    # (a first invocation on a fresh VM loads modules lazily: allow it a second)
    assert_receive {:invoked, %{key: "scv_block:a", hook: "crash.report.background"}, a}, 1_000
    assert_receive {:dispatched, %{script: "b", status: :error}}, 1_000
    refute_received {:effects, _}
    send(a, :release)
    assert_receive {:effects, ^fx}, 2_000
    assert_receive {:dispatched, %{script: "a", status: :ok}}, 2_000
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

    assert_receive {:dispatched, %{script: "a", status: :effect_rejected}}, 2_000
    refute_received {:effects, _}

    # the sync variant may skip alerts: it runs before the alert rules
    assert {:ok, %{effects: ^skip}} =
             env |> Dispatch.run("crash.report", ctx, trigger_id: "crs_4") |> Task.await()
  end

  test "durable handlers become jobs, never inline invocations; durable event hooks are the WAL consumer's",
       %{env: env} do
    install!(env, %{
      "crash.report.background" => [h("a", "scv_ok:a", %{durable: true}), h("c", "scv_ok:c")],
      "events.trigger.background:signup" => [h("b", "scv_ok:b", %{durable: true})]
    })

    # the plain .background handler runs; the durable one goes to the buffer (Ket.Scripts.DurableTest)
    assert :ok = Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: "t")
    assert_receive {:invoked, %{key: "scv_ok:c"}, _}, 1_000
    assert Dispatch.durable_events(env) == MapSet.new(["signup"])
    assert Dispatch.durable_any?()

    # the call site skips durable event handlers: the edge's hook WAL consumer runs them
    assert :ok =
             Dispatch.run(env, "events.trigger.background:signup", fn -> %{} end, trigger_id: "t")

    refute_received {:invoked, %{key: "scv_ok:a"}, _}
    refute_received {:invoked, %{key: "scv_ok:b"}, _}

    install!(env, %{"events.trigger.background:signup" => [h("b", "scv_ok:b")]}, 2)
    assert Dispatch.durable_events(env) == nil
  end

  test "a full .background supervisor sheds", %{env: env} do
    install!(env, %{"crash.report.background" => [h("a", "scv_block:a")]})
    run = fn t -> Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: t) end
    assert :ok = run.("crs_1")
    assert :ok = run.("crs_2")
    assert_receive {:invoked, _, p1}, 2_000
    assert_receive {:invoked, _, p2}, 2_000

    assert :ok = run.("crs_3")
    assert_received {:dispatched, %{status: :shed, trigger_id: "crs_3"}}
    refute_received {:invoked, _, _}

    for p <- [p1, p2], do: send(p, :release)
    assert_receive {:dispatched, %{status: :ok}}, 2_000
    assert_receive {:dispatched, %{status: :ok}}, 2_000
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

    # 2 s, not the 200 ms default: 120 calls in a row, one slow call on a loaded machine must not push the p50 past
    # the budget (budget admission has its own test)
    hooks = fn bp ->
      %{
        "computed.compute:x" => [
          h("a", "scv_ok:stable", %{canary: canary, canary_bp: bp, timeout_ms: 2_000})
        ]
      }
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
    assert %{state: :closed, consecutive_failures: 0} = Dispatch.Breaker.state(key)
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

  test "the breaker also opens on more than 50 % failures over at least 20 calls in 10 s", %{
    env: env
  } do
    # the family's 2 s max budget, not the 200 ms default: one slow first call on a loaded machine raises the p50
    # past a 200 ms budget and the next call is rejected for it (budget admission is tested on its own below)
    install!(env, %{
      "computed.compute:x" => [h("a", "scv_ok:a", %{timeout_ms: 2_000})],
      "computed.compute:y" => [h("a", "scv_throw:a")]
    })

    ok = fn -> Dispatch.run(env, "computed.compute:x", fn -> %{} end, trigger_id: "t") end
    key = {"dpl_a", "computed.compute:x"}

    # alternate success and failure (never 5 in a row) on one key: 11 failures of 21 calls
    for i <- 1..21 do
      if rem(i, 2) == 1,
        do: Dispatch.Breaker.record(key, :error),
        else: assert({:ok, _} = ok.())
    end

    assert %{state: :open, window_calls: 21, window_failures: 11} = Dispatch.Breaker.state(key)
    assert {:error, %{details: %{status: :circuit_open}}} = ok.()

    # 50 % exactly does not open, and an old window does not count
    key2 = {"dpl_b", "computed.compute:x"}
    for i <- 1..20, do: Dispatch.Breaker.record(key2, if(rem(i, 2) == 0, do: :error, else: :ok))
    assert %{state: :closed, window_calls: 20} = Dispatch.Breaker.state(key2)

    :ets.update_element(
      :ket_dispatch_breaker,
      key2,
      {4, System.monotonic_time(:millisecond) - 11_000}
    )

    Dispatch.Breaker.record(key2, :error)
    assert %{state: :closed, window_calls: 1, window_failures: 1} = Dispatch.Breaker.state(key2)
  end

  test "only the probe's success closes an open breaker, and an uncounted probe is handed out again" do
    alias Dispatch.Breaker
    key = {"dpl_probe", "computed.compute:x"}
    for _ <- 1..5, do: Breaker.record(key, :error)
    assert %{state: :open} = Breaker.state(key)

    # a call that started before it opened ends ok: still open
    Breaker.record(key, :ok)
    assert %{state: :open} = Breaker.state(key)
    refute Breaker.allow?(key)

    half_open = fn ->
      :ets.update_element(
        :ket_dispatch_breaker,
        key,
        {3, System.monotonic_time(:millisecond) - 1}
      )
    end

    # the probe is shed before it ran: the next caller gets a probe at once
    half_open.()
    assert Breaker.allow?(key)
    refute Breaker.allow?(key)
    Breaker.record(key, :shed)
    assert Breaker.allow?(key)

    # that probe succeeds: closed
    Breaker.record(key, :ok)
    assert %{state: :closed, consecutive_failures: 0} = Breaker.state(key)
  end

  test "results are validated against the family's result_schema", %{env: env} do
    # the family's 500 ms max, not the 50 ms default the two picks share: a slow first call on a loaded machine left
    # the second under its budget (rejected, not validated)
    budget = %{timeout_ms: 500}

    install!(env, %{
      "ai.onRequest.initialPickModel" => [
        h("a", "scv_num:a", budget),
        h("b", "scv_ok:b", Map.put(budget, :priority, 1))
      ],
      "computed.compute:x" => [h("c", "scv_num:c")]
    })

    # a number is not a ModelPick: that handler failed (fail-open), the next pick is asked; a map without
    # model/chain is no ModelPick either
    assert {:ok, %{results: []}} =
             Dispatch.run(env, "ai.onRequest.initialPickModel", fn -> %{} end, trigger_id: "t")

    assert_received {:dispatched, %{script: "a", status: :invalid_result}}
    assert_received {:dispatched, %{script: "b", status: :invalid_result}}

    # any JSON is a computed value
    assert {:ok, %{results: [42]}} =
             Dispatch.run(env, "computed.compute:x", fn -> %{} end, trigger_id: "t")

    alias Ket.Scripts.Dispatch.Result

    assert Result.valid?("ModelPick", "cheaper") and
             Result.valid?("ModelPick", %{"chain" => ["m1", "m2"]})

    assert Result.valid?("ModelPick", ["a", %{"model" => "mdl_1"}])
    refute Result.valid?("ModelPick", []) or Result.valid?("ModelPick", %{"chain" => []})

    assert Result.valid?("string | undefined", "on") and
             Result.valid?("string | undefined", %{"variant" => "b"})

    refute Result.valid?("string | undefined", "") or Result.valid?("string | undefined", 3)

    assert Result.valid?("TransformResult | void", %{
             "drop" => ["e1"],
             "set" => %{"e2" => %{"a" => 1}}
           })

    refute Result.valid?("TransformResult | void", %{"drop" => [1]}) or
             Result.valid?("TransformResult | void", [])

    refute Result.valid?("TransformResult | void", %{"other" => 1})
    assert Result.valid?("PolicyTargetResult | undefined", %{"dims" => %{"a" => 1.5}})
    refute Result.valid?("PolicyTargetResult | undefined", %{"dims" => %{"a" => "x"}})
    refute Result.valid?("AiUpstreamRequest", "x")
    assert Result.valid?("Response | JsonValue", "anything") and Result.valid?("ModelPick", nil)
  end

  test "a call whose remaining budget is under 2 ms + the hook's p50 is rejected, and the p50 decays",
       %{env: env} do
    install!(env, %{"computed.compute:x" => [h("a", "scv_ok:a")]})
    p50 = {:p50, "dpl_a", "computed.compute:x"}
    :ets.insert(:ket_dispatch_stats, {p50, 150_000, 10})

    assert {:error, %{details: %{status: :rejected}}} =
             Dispatch.run(env, "computed.compute:x", fn -> %{} end,
               trigger_id: "t",
               deadline_ms: 100
             )

    refute_received {:invoked, _, _}
    assert [{_, decayed, 10}] = :ets.lookup(:ket_dispatch_stats, p50)
    assert decayed < 150_000

    # a budget above the p50 runs, and its duration feeds the estimate
    assert {:ok, _} =
             Dispatch.run(env, "computed.compute:x", fn -> %{} end,
               trigger_id: "t",
               deadline_ms: 200
             )

    assert [{_, _, 11}] = :ets.lookup(:ket_dispatch_stats, p50)
  end

  test "the bridge context carries the hook, its op allowlist and limits, the chain and the app user",
       %{env: env} do
    install!(env, %{
      "computed.compute:x" => [h("a", "scv_ok:a")],
      "crash.report.background" => [h("b", "scv_ok:b")],
      "insights.transform:t" => [h("c", "scv_ok:c")]
    })

    origin = %{depth: 2, chain: ["z|events.trigger:signup"]}

    {:ok, _} =
      Dispatch.run(env, "computed.compute:x", fn -> %{} end,
        trigger_id: "t",
        user: "alice",
        origin: origin
      )

    assert_received {:invoked, %{inv: inv}, _}
    [{_, ctx, _}] = :ets.lookup(:ket_bridge_ctx, inv)

    assert %{
             hook: "computed.compute:x",
             family: "computed.compute",
             script: "a",
             deployment_id: "dpl_a",
             depth: 2,
             chain: ["z|events.trigger:signup"],
             app_user: "alice",
             request_path: true,
             limits: %{bridge_calls: 10, net_fetch: 1}
           } = ctx

    refute "flags.set_state" in ctx.ops_allowed
    assert "user.kv.get" in ctx.ops_allowed
    assert ctx.idempotency_key == Runtime.idempotency_key("computed.compute:x", "t", "dpl_a")

    :ok = Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: "t2")
    assert_receive {:invoked, %{inv: inv}, _}, 2_000
    [{_, ctx, _}] = :ets.lookup(:ket_bridge_ctx, inv)
    assert %{variant: :background, limits: %{bridge_calls: 100, net_fetch: 10}} = ctx
    assert "flags.set_state" in ctx.ops_allowed

    {:ok, _} =
      env |> Dispatch.run("insights.transform:t", fn -> %{} end, trigger_id: "t3") |> Task.await()

    assert_received {:invoked, %{inv: inv}, _}
    assert [{_, %{ops_allowed: []}, _}] = :ets.lookup(:ket_bridge_ctx, inv)
  end

  test "loop protection: a handler whose script|hook is already in the event's chain is skipped",
       %{env: env} do
    install!(env, %{
      "events.trigger.background:signup" => [h("a", "scv_ok:a"), h("b", "scv_ok:b")]
    })

    props = %{"$script_depth" => 1, "$script_chain" => ["a|events.trigger:signup", 7]}
    assert %{depth: 1, chain: ["a|events.trigger:signup"]} = origin = Dispatch.origin(props, :sk)
    assert Dispatch.origin(%{"plan" => "pro"}, :sk) == nil
    # an end user's (public-key) event cannot forge a chain or depth
    assert Dispatch.origin(props, :pk) == nil

    assert :ok =
             Dispatch.run(env, "events.trigger.background:signup", fn -> %{} end,
               trigger_id: "evt_1",
               origin: origin
             )

    assert_receive {:invoked, %{key: "scv_ok:b"}, _}, 2_000
    refute_receive {:invoked, %{key: "scv_ok:a"}, _}, 100

    # every handler in the chain: nothing runs, the ctx is never built
    origin = %{depth: 2, chain: ["a|events.trigger:signup", "b|events.trigger:signup"]}

    assert :none =
             Dispatch.run(env, "events.trigger.background:signup", fn -> flunk("ctx built") end,
               trigger_id: "evt_2",
               origin: origin
             )
  end

  test "a node without the dispatcher and no scripts node: handlers are rejected, fail modes apply",
       %{env: env} do
    install!(env, %{
      "computed.compute:x" => [h("a", "scv_ok:a")],
      "flags.evaluate:beta" => [h("b", "scv_ok:b")],
      "crash.report" => [h("c", "scv_ok:c")],
      "crash.report.background" => [h("d", "scv_ok:d")]
    })

    stop_supervised!(Dispatch)
    # pg has seen the group member go
    _ = :sys.get_state(Ket.Cluster)
    assert Ket.Cluster.members(:scripts) == []
    # the registry is per node, so handlers are still found
    assert [_] = Dispatch.handlers(env, "computed.compute:x")

    assert {:error, %{code: :hook_failed, details: %{status: :rejected}}} =
             Dispatch.run(env, "computed.compute:x", fn -> %{} end, trigger_id: "t")

    assert {:ok, %{results: []}} =
             Dispatch.run(env, "flags.evaluate:beta", fn -> %{} end, trigger_id: "t")

    assert {:ok, %{results: []}} =
             env |> Dispatch.run("crash.report", fn -> %{} end, trigger_id: "t") |> Task.await()

    assert :ok = Dispatch.run(env, "crash.report.background", fn -> %{} end, trigger_id: "t")
    refute_received {:invoked, _, _}
  end

  test "forwarded invocations run on the scripts node: run_remote and the inline post-ack path",
       %{env: env} do
    install!(env, %{"crash.report" => [h("a", "scv_ok:a")]})

    # what a forwarding node calls over :erpc: post-ack sync answers inline instead of with a task
    assert {:ok, %{results: [%{"k" => "scv_ok:a"}]}} =
             Dispatch.run_remote(env, "crash.report", %{"n" => 1}, trigger_id: "t")

    assert {:ok, %{results: [], effects: []}} =
             Dispatch.run_remote(env, "crash.nope", %{}, trigger_id: "t")

    assert node() in Ket.Cluster.members(:scripts)
  end

  test "install broadcasts the registry to every node; a newer version wins; reload reads the source",
       %{env: env} do
    # another node's view: a subscriber that is not the installing process (broadcast_from skips the sender)
    test = self()

    spawn_link(fn ->
      Phoenix.PubSub.subscribe(Ket.PubSub, Dispatch.Registry.topic())
      send(test, :subscribed)

      receive do
        msg -> send(test, {:peer, msg})
      end
    end)

    assert_receive :subscribed
    install!(env, %{"crash.report" => [h("a", "scv_ok:a")]}, 5)
    assert_receive {:peer, {:scripts_registry, ^env, 5, %{hooks: %{"crash.report" => _}}}}

    # an older version arriving late (another node's broadcast) does not replace it
    send(
      Process.whereis(Dispatch.Registry),
      {:scripts_registry, env, 4,
       %{project_id: "p", org_id: "o", hooks: %{}, events: MapSet.new()}}
    )

    _ = :sys.get_state(Dispatch.Registry)
    assert [_] = Dispatch.handlers(env, "crash.report")

    # a starting node asks its peers: they answer with every row
    send(Process.whereis(Dispatch.Registry), {:scripts_registry_sync, self()})
    assert_receive {:scripts_registry, ^env, 5, _}

    # without a configured source reload reads Ket.Scripts.Deployments (test/ket/scripts/deployments_test.exs)

    defmodule Source do
      @moduledoc false
      alias Ket.Scripts.DispatchTest
      def fetch("env_gone" <> _), do: :none

      def fetch(_env),
        do:
          {:ok,
           %{
             version: 9,
             project_id: "prj_t",
             org_id: "org_t",
             hooks: %{
               "computed.compute:x" => [
                 Map.put(DispatchTest.handler("z"), :ttl_ms, 5)
               ]
             }
           }}
    end

    Application.put_env(:ket, Dispatch, registry_source: Source)
    on_exit(fn -> Application.delete_env(:ket, Dispatch) end)
    assert {:ok, %{version: 9, hooks: 1}} = Dispatch.reload(env)
    assert [] = Dispatch.handlers(env, "crash.report")
    assert [%{script: "z"}] = Dispatch.handlers(env, "computed.compute:x")

    gone = "env_gone" <> String.slice(env, 4, 99)
    :ok = Dispatch.install(gone, registry(%{"crash.report" => [h("a", "scv_ok:a")]}))
    assert {:ok, %{hooks: 0}} = Dispatch.reload(gone)
    assert [] = Dispatch.handlers(gone, "crash.report")
    assert Dispatch.installed(gone) == nil
    # no invented version: a later install of the same version applies again
    assert {:ok, %{hooks: 0}} = Dispatch.reload(gone)
    :ok = Dispatch.install(gone, registry(%{"crash.report" => [h("a", "scv_ok:a")]}))
    assert [_] = Dispatch.handlers(gone, "crash.report")
  end

  test "introspection: installed handlers, breakers, reset and per-hook stats", %{env: env} do
    canary = %{
      deployment_id: "dpl_can",
      version_key: "scv_ok:can",
      scv_id: "scv_can",
      capabilities: []
    }

    install!(env, %{
      "computed.compute:x" => [
        h("a", "scv_throw:a", %{prefilter: fn _ -> true end, canary: canary, canary_bp: 0}),
        h("b", "scv_ok:b", %{priority: 1})
      ]
    })

    assert %{version: 1, hooks: [%{hook: "computed.compute:x", variant: :sync, handlers: [a, b]}]} =
             Dispatch.installed(env)

    assert %{script: "a", prefilter: true, canary_bp: 0, canary: %{deployment_id: "dpl_can"}} = a
    assert %{script: "b", prefilter: false, stable: %{deployment_id: "dpl_b"}} = b
    refute inspect(Dispatch.installed(env)) =~ "#Function"
    assert Dispatch.installed(Ket.ID.generate("env")) == nil

    for _ <- 1..5, do: Dispatch.run(env, "computed.compute:x", fn -> %{} end, trigger_id: "t")

    breakers = Dispatch.breakers(env)

    assert Enum.sort(Enum.map(breakers, &{&1.deployment_id, &1.hook})) ==
             [
               {"dpl_a", "computed.compute:x"},
               {"dpl_b", "computed.compute:x"},
               {"dpl_can", "computed.compute:x"}
             ]

    a_state = Enum.find(breakers, &(&1.deployment_id == "dpl_a")).nodes[node()]
    assert %{state: :open, consecutive_failures: 5} = a_state

    stats = Dispatch.stats(env)
    assert %{counts: %{error: 5, ok: 5}} = stats["computed.compute:x"]
    assert %{p50_us: p50, samples: 5} = stats["computed.compute:x"].p50["dpl_b"]
    assert p50 > 0

    assert {:ok, %{nodes: [n]}} = Dispatch.reset_breaker(env, "dpl_a", "computed.compute:x")
    assert n == node()
    assert %{state: :closed} = Dispatch.Breaker.state({"dpl_a", "computed.compute:x"})

    # another environment's deployment is not this env's to reset
    assert {:error, %{code: :not_found}} =
             Dispatch.reset_breaker(env, "dpl_other", "computed.compute:x")

    assert {:error, %{code: :not_found}} =
             Dispatch.reset_breaker(Ket.ID.generate("env"), "dpl_a", "computed.compute:x")
  end

  def handler(script), do: h(script, "scv_ok:" <> script)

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
