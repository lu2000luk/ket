defmodule Ket.Scripts.DurableTest do
  # Durable hooks (03 §10): call-site jobs (DurableBuffer), always-durable enqueue, Ket.Scripts.Jobs.Invoke with
  # retries, version pinning, dead letters and the large-ctx offload, through the real Runtime.invoke against a
  # stand-in workerd. A handler's behaviour comes from its version key `scv_<mode>:<tag>`. Not async: Oban, the
  # dispatcher tables and the registry are node-global.
  use Ket.RepoCase, async: false

  alias Ket.Scripts.{Bridge, DeadLetters, Dispatch, Runtime}
  alias Ket.Scripts.Dispatch.DurableBuffer
  alias Ket.Scripts.Jobs.Invoke
  alias Oban.Job

  @moduletag :capture_log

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
      idem = List.first(get_req_header(conn, "ket-idempotency-key"))
      seen = %{key: key, hook: hook, idem: idem, ctx: ctx}
      send(Application.fetch_env!(:ket, :durable_test_pid), {:invoked, seen})

      case key |> String.trim_leading("scv_") |> String.split(":") do
        ["throw" | _] ->
          json(conn, %{error: %{name: "Error", message: "boom"}, effects: [], logs: []})

        _ ->
          json(conn, %{result: nil, effects: [], logs: []})
      end
    end

    defp json(conn, map), do: send_resp(conn, 200, Jason.encode!(map))
  end

  setup do
    start_supervised!(Runtime.Watchdog)
    dir = Path.join(System.tmp_dir!(), "ket-dur-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    start_supervised!({Bridge, sock: Path.join(dir, "bridge.sock")})
    wd = Path.join(dir, "wd.sock")
    start_supervised!({Bandit, plug: Standin, ip: {:local, wd}, port: 0, startup_log: false})
    start_supervised!({Finch, name: Runtime.Finch})
    :persistent_term.put({Runtime, :max_inflight}, 64)
    :ets.insert(:ket_wd_procs, {{:default, 0}, self(), wd, "boot", :ready, 0})
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    Application.put_env(:ket, :durable_test_pid, self())
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))

    on_exit(fn ->
      Application.delete_env(:ket, :durable_test_pid)
      Application.delete_env(:ket, Ket.Storage)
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

  defp install!(env, hooks, version \\ 1),
    do:
      :ok =
        Dispatch.install(env, %{
          version: version,
          project_id: "prj_t",
          org_id: "org_t",
          hooks: hooks
        })

  defp jobs(queue \\ "scripts"),
    do: Repo.all(from j in Job, where: j.queue == ^queue, order_by: j.id)

  defp drain(queue \\ :scripts),
    do: Oban.drain_queue(queue: queue, with_scheduled: true, with_recursion: true)

  test "a durable .background handler becomes a job; the job runs it with the durable limits", %{
    env: env
  } do
    install!(env, %{"crash.report.background" => [h("a", "scv_ok:a", %{durable: true})]})

    assert :ok =
             Dispatch.run(env, "crash.report.background", fn -> %{"n" => 1} end,
               trigger_id: "crs_1",
               user: "usr_1"
             )

    refute_received {:invoked, _}
    :ok = DurableBuffer.flush()

    assert [%Job{worker: "Ket.Scripts.Jobs.Invoke", args: args}] = jobs()
    key = Runtime.idempotency_key("crash.report.background", "crs_1", "dpl_a")

    assert %{
             "hook" => "crash.report.background",
             "scr" => "scr_a",
             "dpl" => "dpl_a",
             "key" => ^key
           } =
             args

    assert %{success: 1} = drain()
    assert_received {:invoked, %{key: "scv_ok:a", idem: ^key, ctx: %{"n" => 1} = ctx}}
    assert %{"attempt" => 1, "deployment" => "dpl_a", "depth" => 0} = ctx["invocation"]
  end

  test "an always-durable hook enqueues one job per handler of the path and its alias before it returns",
       %{env: env} do
    install!(env, %{
      "users.deleted" => [h("a", "scv_ok:a")],
      "users.deleted.background" => [h("b", "scv_ok:b")]
    })

    assert :ok = Dispatch.run(env, "users.deleted", fn -> %{"d" => 1} end, trigger_id: "dsr_1")

    assert ["users.deleted", "users.deleted.background"] =
             jobs() |> Enum.map(& &1.args["hook"]) |> Enum.sort()

    assert Dispatch.enqueue(env, "cohorts.entered:vip", fn -> flunk("ctx built") end,
             trigger_id: "x"
           ) ==
             :none

    assert %{success: 2} = drain()
  end

  test "a failing invocation retries with a growing attempt, then is a dead letter", %{env: env} do
    test = self()

    :telemetry.attach(
      "durable-dead",
      [:ket, :scripts, :dead_letter],
      fn _, _, meta, _ -> send(test, {:dead, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("durable-dead") end)
    install!(env, %{"crash.report.background" => [h("a", "scv_throw:a", %{durable: true})]})

    [args] =
      Dispatch.durable_jobs(env, "crash.report.background", %{}, trigger_id: "crs_2")

    # a WAL first attempt already failed: the job continues the count
    assert 1 = Invoke.spill([Map.put(args, "a0", 1)], :scripts_spill)
    assert %{discard: 1} = drain(:scripts_spill)

    attempts =
      for _ <- 1..5 do
        assert_received {:invoked, %{ctx: %{"invocation" => %{"attempt" => n}}}}
        n
      end

    assert attempts == [2, 3, 4, 5, 6]
    assert_received {:dead, %{hook: "crash.report.background", env_id: ^env}}

    assert {:ok, %{dead_letters: [%{hook: "crash.report.background", attempts: 5} = dl]}} =
             DeadLetters.list(env)

    assert {:ok, %{state: "available"}} = DeadLetters.retry(env, dl.id)
  end

  test "a retry keeps its deployment while the registry has it, else takes the current one", %{
    env: env
  } do
    canary = %{
      deployment_id: "dpl_c",
      version_key: "scv_ok:canary",
      scv_id: "scv_c",
      capabilities: []
    }

    install!(env, %{
      "crash.report.background" => [
        h("a", "scv_ok:stable", %{durable: true, canary: canary, canary_bp: 0})
      ]
    })

    [args] = Dispatch.durable_jobs(env, "crash.report.background", %{}, trigger_id: "crs_3")
    assert args["dpl"] == "dpl_a"

    assert :ok = Dispatch.run_durable(%{args | "dpl" => "dpl_c"}, 2)
    assert_received {:invoked, %{key: "scv_ok:canary"}}

    # rolled back or replaced: gone from the registry
    assert :ok = Dispatch.run_durable(%{args | "dpl" => "dpl_gone"}, 2)
    assert_received {:invoked, %{key: "scv_ok:stable"}}

    # the script no longer handles the hook: the job is cancelled
    install!(env, %{"crash.report.background" => [h("b", "scv_ok:b", %{durable: true})]}, 2)
    assert {:cancel, :deployment_gone} = Dispatch.run_durable(args, 1)
    assert 1 = Invoke.spill([args], :scripts)
    assert %{cancelled: 1} = drain()
  end

  test "a prefilter skips without failing; an open breaker snoozes the job", %{env: env} do
    install!(env, %{
      "crash.report.background" => [
        h("a", "scv_ok:a", %{durable: true, prefilter: fn ctx -> ctx["go"] == true end})
      ]
    })

    [args] = Dispatch.durable_jobs(env, "crash.report.background", %{}, trigger_id: "crs_4")
    assert :ok = Dispatch.run_durable(args, 1)
    refute_received {:invoked, _}

    for _ <- 1..5, do: Dispatch.Breaker.record({"dpl_a", "crash.report.background"}, :error)
    assert {:error, :circuit_open} = Dispatch.run_durable(%{args | "ctx" => %{"go" => true}}, 1)

    assert {:snooze, 30} =
             Invoke.perform(%Job{args: %{args | "ctx" => %{"go" => true}}, attempt: 1})
  end

  test "a ctx over 48 KiB goes to object storage and comes back for the job", %{env: env} do
    install!(env, %{"crash.report.background" => [h("a", "scv_ok:a", %{durable: true})]})
    big = %{"blob" => String.duplicate("z", 60_000)}
    [args] = Dispatch.durable_jobs(env, "crash.report.background", big, trigger_id: "crs_5")
    assert 1 = Invoke.spill([args], :scripts)

    assert [%Job{args: %{"ctx" => nil, "ctx_ref" => ref}}] = jobs()
    assert {:ok, _} = Ket.Storage.get(ref)
    assert %{success: 1} = drain()
    assert_received {:invoked, %{ctx: %{"blob" => blob}}}
    assert byte_size(blob) == 60_000
    # deleted once the job succeeded
    assert {:error, _} = Ket.Storage.get(ref)
  end

  test "an insert that fails drops the invocations with a counter", %{env: env} do
    test = self()

    :telemetry.attach(
      "durable-drop",
      [:ket, :scripts, :hook, :dropped],
      fn _, m, meta, _ -> send(test, {:dropped, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("durable-drop") end)
    install!(env, %{"users.deleted" => [h("a", "scv_ok:a")]})
    stop_supervised!(Oban)

    assert {:error, %Ket.Error{code: :unavailable}} =
             Dispatch.run(env, "users.deleted", fn -> %{} end, trigger_id: "dsr_2")

    assert_received {:dropped, %{count: 1}, %{env: ^env, reason: :insert_failed}}
  end

  test "dead letters of the spill queue are listed too", %{env: env} do
    Repo.insert!(%Job{
      worker: "Ket.Scripts.Jobs.Invoke",
      queue: "scripts_spill",
      state: "discarded",
      args: %{"env" => env, "hook" => "events.trigger.background:signup"},
      attempt: 5,
      max_attempts: 5,
      errors: [],
      discarded_at: DateTime.utc_now()
    })

    assert {:ok, %{dead_letters: [%{hook: "events.trigger.background:signup"}]}} =
             DeadLetters.list(env)
  end

  test "the call-site buffer sheds past its cap even while its insert stalls", %{env: env} do
    test = self()

    :telemetry.attach(
      "durable-buffer-shed",
      [:ket, :scripts, :hook, :dropped],
      fn _, m, meta, _ -> send(test, {:dropped, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("durable-buffer-shed") end)
    # the insert never fails over to Oban here: the buffer is only counted
    stop_supervised!(Oban)
    # a stalled insert: casts pile up unprocessed
    :ok = :sys.suspend(DurableBuffer)
    args = for i <- 1..6_000, do: %{"env" => env, "n" => i}
    :ok = DurableBuffer.add(args)
    refute_received {:dropped, _, %{reason: :buffer_full}}
    :ok = DurableBuffer.add(args)
    assert_received {:dropped, %{count: 2_000}, %{env: ^env, reason: :buffer_full}}
    :ok = :sys.resume(DurableBuffer)

    # the insert releases the room
    :ok = DurableBuffer.flush()
    :ok = DurableBuffer.add([%{"env" => env}])
    refute_received {:dropped, _, %{reason: :buffer_full}}
    :ok = DurableBuffer.flush()
  end
end
