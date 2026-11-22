defmodule Ket.Scripts.EventHooksTest do
  # Ingest's event hooks (03 §6.3) end to end below the HTTP edge: `EventHooks.sync/2` and `background/2` over WAL-form
  # rows, the user's shard owner (the app's `state` role, app DB store), the real dispatcher and Runtime.invoke against
  # a stand-in workerd on a unix socket. A handler's behaviour comes from its version key `scv_<mode>:<tag>`.
  use Ket.RepoCase, async: false

  alias Ket.Scripts.{Bridge, Dispatch, EventHooks, Runtime}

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
      idem = List.first(get_req_header(conn, "ket-idempotency-key"))
      seen = %{key: key, hook: hook, idem: idem}
      send(Application.fetch_env!(:ket, :event_hooks_test_pid), {:invoked, seen, ctx})
      [mode | _] = key |> String.trim_leading("scv_") |> String.split(":")
      reply(conn, mode, String.to_integer(deadline))
    end

    defp reply(conn, "slow", ms) do
      receive do
      after
        ms -> send_resp(conn, 504, "")
      end
    end

    defp reply(conn, "throw", _ms),
      do: json(conn, %{error: %{name: "Error", message: "boom"}, effects: [], logs: []})

    defp reply(conn, "ok", _ms), do: json(conn, %{result: nil, effects: [], logs: []})

    defp json(conn, map), do: send_resp(conn, 200, Jason.encode!(map))
  end

  defmodule Counts do
    @moduledoc false
    @behaviour Ket.Scripts.EventHooks
    @impl true
    def event_counts(_env, _user, names), do: Map.new(names, &{&1, 10})
  end

  defmodule StuckCounts do
    @moduledoc false
    @behaviour Ket.Scripts.EventHooks
    @impl true
    def event_counts(_env, _user, _names) do
      receive do
        :never -> %{}
      end
    end
  end

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-evh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 4, scripts_max_inflight: 4})
    Application.put_env(:ket, :event_hooks_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:ket, :event_hooks_test_pid)
      Ket.Shard.flush()
    end)

    env = Ket.ID.generate("env")
    %{env: env, ctx: %{env_id: env, key_kind: :pk, key_id: nil, received_at: 7, import?: false}}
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

  defp install!(env, hooks),
    do:
      :ok =
        Dispatch.install(env, %{version: 1, project_id: "prj_t", org_id: "org_t", hooks: hooks})

  # a WAL-form row `{event, columns}` (`Ket.Ingest.Rows`)
  defp row(name, app, opts \\ []) do
    uuid = opts[:uuid] || Ket.ID.uuid7()
    props = Jason.encode!(opts[:props] || %{"plan" => "pro"})
    verified = Keyword.get(opts, :verified, true)

    ev =
      {name, 1_700_000_000_000, opts[:anon], app, nil, nil, 0, uuid, props, nil, nil, [], [],
       verified}

    {ev, %{received_at: DateTime.from_unix!(1_700_000_000_123, :millisecond), os: "iOS"}}
  end

  defp invoked do
    assert_receive {:invoked, seen, ctx}, 3_000
    {seen, ctx}
  end

  defp invoked(hook) do
    assert_receive {:invoked, %{hook: ^hook} = seen, ctx}, 3_000
    {seen, ctx}
  end

  defp setting(app_key, key, value) do
    old = Application.get_env(:ket, app_key, [])
    Application.put_env(:ket, app_key, Keyword.put(old, key, value))
    on_exit(fn -> Application.put_env(:ket, app_key, old) end)
  end

  test "sync hooks run once per event at the user's owner with exact trigger counts; a replay runs nothing",
       %{env: env, ctx: ctx} do
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a")]})
    rows = [row("buy", "u1"), row("buy", "u1"), row("buy", "u2"), row("other", "u1")]

    assert EventHooks.sync(ctx, rows) == %{ok: 3, timed_out: 0, failed: 0}

    seen = for _ <- 1..3, do: invoked()
    refute_receive {:invoked, _, _}, 100

    by_user = Enum.group_by(seen, fn {_, c} -> c["user"]["appId"] end)
    assert [1, 2] = for({_, c} <- by_user["u1"], do: c["userTriggerCount"])
    assert [{_, %{"userTriggerCount" => 1}}] = by_user["u2"]

    {s, c} = hd(by_user["u1"])
    [{ev, _} | _] = rows
    trigger = Ecto.UUID.load!(elem(ev, 7))
    assert s.hook == "events.trigger:buy"
    assert s.idem == Runtime.idempotency_key("events.trigger:buy", trigger, "dpl_a")

    assert %{
             "id" => "evt_" <> _,
             "name" => "buy",
             "ts" => 1_700_000_000_000,
             "receivedAt" => 1_700_000_000_123,
             "props" => %{"plan" => "pro"},
             "source" => "sdk",
             "context" => %{"os" => "iOS"}
           } = c["event"]

    assert %{"verified" => true, "counts" => %{"buy" => 1}, "id" => "usr_" <> _} = c["user"]
    assert c["data"] == %{}

    # the same batch again: the owner dedupes every event
    assert EventHooks.sync(ctx, rows) == %{ok: 0, timed_out: 0, failed: 0}
    refute_receive {:invoked, _, _}, 200
    {:ok, 2} = Ket.Shard.trigger_count(env, c["user"]["id"], "buy")
  end

  test "an event with both variants is dispatched once from sync; background-only events after the ack",
       %{env: env, ctx: ctx} do
    install!(env, %{
      "events.trigger:buy" => [h("a", "scv_ok:a")],
      "events.trigger.background:buy" => [h("b", "scv_ok:b")],
      "events.trigger.background:view" => [h("c", "scv_ok:c")]
    })

    rows = [row("buy", "u1"), row("view", "u1")]
    assert EventHooks.sync(ctx, rows) == %{ok: 1, timed_out: 0, failed: 0}
    hooks = for _ <- 1..2, do: invoked()

    assert hooks |> Enum.map(&elem(&1, 0).hook) |> Enum.sort() ==
             ["events.trigger.background:buy", "events.trigger:buy"]

    # both see the same count: one dedupe, one increment
    assert Enum.all?(hooks, fn {_, c} -> c["userTriggerCount"] == 1 end)
    refute_receive {:invoked, _, _}, 100

    assert EventHooks.background(ctx, rows) == :ok
    {s, c} = invoked()
    assert s.hook == "events.trigger.background:view"
    assert c["userTriggerCount"] == 1
    refute_receive {:invoked, _, _}, 100

    # replayed after the ack: nothing again
    assert EventHooks.background(ctx, rows) == :ok
    assert EventHooks.sync(ctx, rows) == %{ok: 0, timed_out: 0, failed: 0}
    refute_receive {:invoked, _, _}, 200
  end

  test "a slow hook counts as timed out at the cap and still runs; a throwing one as failed", %{
    env: env,
    ctx: ctx
  } do
    # the cap leaves room for a cold owner load from the app DB; the slow hook runs well past it
    setting(:ingest, :sync_hook_max_ms, 500)
    test = self()

    :telemetry.attach(
      "event-hooks-test",
      [:ket, :scripts, :dispatch],
      fn _, _, meta, _ -> send(test, {:dispatched, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("event-hooks-test") end)

    install!(env, %{
      "events.trigger:slow" => [h("a", "scv_slow:a", %{timeout_ms: 1_500})],
      "events.trigger:bad" => [h("b", "scv_throw:b")]
    })

    assert EventHooks.sync(ctx, [row("slow", "u1"), row("bad", "u2")]) ==
             %{ok: 0, timed_out: 1, failed: 1}

    assert for(_ <- 1..2, do: elem(invoked(), 0).hook) |> Enum.sort() ==
             ["events.trigger:bad", "events.trigger:slow"]

    # the timed-out invocation kept running until its own deadline
    assert_receive {:dispatched, %{script: "a", status: :timeout}}, 5_000
  end

  test "anonymous events dedupe on the receiving node, with no counter", %{env: env, ctx: ctx} do
    install!(env, %{"events.trigger:view" => [h("a", "scv_ok:a")]})
    u = Ket.ID.uuid7()
    rows = [row("view", nil, anon: "a1", uuid: u), row("view", nil, anon: "a1", uuid: u)]

    assert EventHooks.sync(ctx, rows) == %{ok: 1, timed_out: 0, failed: 0}
    {_, c} = invoked()
    assert c["userTriggerCount"] == 0
    assert %{"appId" => nil, "anonymousId" => "a1"} = c["user"]

    assert EventHooks.sync(ctx, rows) == %{ok: 0, timed_out: 0, failed: 0}
    refute_receive {:invoked, _, _}, 200
  end

  test "unverified events say so; imports run no hooks; no handler means no work", %{
    env: env,
    ctx: ctx
  } do
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a")]})
    assert EventHooks.sync(%{ctx | import?: true}, [row("buy", "u1")]) == nil
    assert EventHooks.sync(ctx, [row("login", "u1")]) == nil
    assert EventHooks.sync(%{ctx | env_id: Ket.ID.generate("env")}, [row("buy", "u1")]) == nil

    assert %{ok: 1} = EventHooks.sync(ctx, [row("buy", "u1", verified: false)])
    {_, c} = invoked()
    assert c["user"]["verified"] == false
  end

  test "one deadline bounds the whole batch: a stuck count source and more users than the concurrency",
       %{
         env: env,
         ctx: ctx
       } do
    setting(:ingest, :sync_hook_max_ms, 300)
    setting(EventHooks, :counts_source, StuckCounts)
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a")]})
    rows = for i <- 1..40, do: row("buy", "u#{i}")

    task = Task.async(fn -> EventHooks.sync(ctx, rows) end)

    # each user's shard call used to get the full wait, 32 at a time, with an unbounded count source in between
    assert {:ok, %{ok: 0, timed_out: 40, failed: 0}} = Task.yield(task, 5_000)
    refute_receive {:invoked, _, _}, 200
  end

  test "an owner that does not confirm in time counts as timed out, and its hooks still run", %{
    env: env,
    ctx: ctx
  } do
    setting(:ingest, :sync_hook_max_ms, 300)
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a")]})
    user = Ket.ID.derive_user(env, :app_user, "u1")
    pid = Process.whereis(Ket.Shard.name(Ket.Shard.partition({env, user})))
    :ok = :sys.suspend(pid)

    out =
      try do
        EventHooks.sync(ctx, [row("buy", "u1")])
      after
        :sys.resume(pid)
      end

    assert out == %{ok: 0, timed_out: 1, failed: 0}
    assert {_, %{"userTriggerCount" => 1}} = invoked("events.trigger:buy")
  end

  test "a counter the owner does not have starts from the stored history", %{env: env, ctx: ctx} do
    setting(EventHooks, :counts_source, Counts)
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a")]})

    assert %{ok: 2} = EventHooks.sync(ctx, [row("buy", "u1"), row("buy", "u1")])
    counts = for _ <- 1..2, do: elem(invoked("events.trigger:buy"), 1)["userTriggerCount"]
    assert Enum.sort(counts) == [11, 12]
  end

  test "a script-emitted event: ctx.data, and the emitting (script, hook) is skipped", %{
    env: env,
    ctx: ctx
  } do
    install!(env, %{"events.trigger:buy" => [h("a", "scv_ok:a"), h("b", "scv_ok:b")]})

    props = %{
      "$source" => "script",
      "$script_data" => %{"k" => 1},
      "$script_depth" => 1,
      "$script_chain" => ["a|events.trigger:buy"]
    }

    assert %{ok: 1} = EventHooks.sync(%{ctx | key_kind: :sk}, [row("buy", "u1", props: props)])
    {s, c} = invoked()
    assert s.key == "scv_ok:b"
    assert c["data"] == %{"k" => 1}
    assert c["event"]["source"] == "script"
    refute Map.has_key?(c["event"]["props"], "$script_data")
    refute_receive {:invoked, _, _}, 100
  end
end
