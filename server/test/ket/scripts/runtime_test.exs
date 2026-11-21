defmodule Ket.Scripts.RuntimeTest do
  # Real workerd processes (KET_WORKERD_BIN or `workerd` on PATH; tagged :workerd, excluded when missing).
  # KET_TEST_CGROUP=1 runs them under cgroup limits plus the :cgroup tests
  # (needs DMIX_DOCKER_ARGS="--cgroupns=private --cap-add SYS_ADMIN").
  use ExUnit.Case, async: false

  alias Ket.Scripts.Runtime
  alias Ket.Test.ScriptsBridge

  @events [
    [:ket, :scripts, :proc, :ready],
    [:ket, :scripts, :proc, :down],
    [:ket, :scripts, :watchdog, :kill],
    [:ket, :scripts, :quarantine]
  ]

  test "readiness includes workerd only when the scripts role runs the runtime" do
    boot = Application.fetch_env!(:ket, :boot)
    refute Keyword.has_key?(Ket.Health.checks(), :workerd)
    Application.put_env(:ket, :start_runtime, true)
    on_exit(fn -> Application.put_env(:ket, :start_runtime, false) end)
    assert Keyword.has_key?(Ket.Health.checks(), :workerd) == :scripts in boot[:roles]
  end

  test "the idempotency key is stable per (hook, trigger, deployment) and differs for the .background twin" do
    k = Runtime.idempotency_key("crash.report", "evt_1", "dpl_1")
    assert k == Runtime.idempotency_key("crash.report", "evt_1", "dpl_1")
    assert k =~ ~r/^[0-9a-f]{64}$/
    refute k == Runtime.idempotency_key("crash.report.background", "evt_1", "dpl_1")
    refute k == Runtime.idempotency_key("crash.report", "evt_2", "dpl_1")
  end

  describe "without workerd" do
    test "all processes down is script_unavailable and not ready" do
      start_supervised!(Runtime.Watchdog)
      :ets.insert(:ket_wd_procs, {{:default, 0}, self(), "x", "b", :dead, 0})

      assert {:error, %{code: :script_unavailable}} =
               Runtime.Router.pick(:default, "scv_a:0:0", 4)

      assert Runtime.check() == {:error, :no_ready_workerd}
    end

    test "the watchdog does not kill a process lifetime that already restarted" do
      start_supervised!(Runtime.Watchdog)
      row = {{:default, 0}, self(), "x", "new-boot", :ready, 1}
      :ets.insert(:ket_wd_procs, row)
      :ets.insert(:ket_inflight, {"inv_1", {:default, 0}, "new-boot", 0, "scv_a:0:0", :running})

      assert Runtime.Watchdog.kill({:default, 0}, self(), "old-boot") == :stale
      assert :ets.lookup(:ket_wd_procs, {:default, 0}) == [row]
      assert [{_, _, _, _, _, :running}] = :ets.lookup(:ket_inflight, "inv_1")
      assert :ets.info(:ket_wd_suspects, :size) == 0
    end
  end

  describe "with workerd" do
    @describetag :workerd

    setup :workerd_env

    test "starts the configured number of processes and serves invokes", %{dir: dir} do
      start_runtime(dir, procs: 2)
      assert Runtime.check() == :ok

      assert {:ok,
              %{"result" => %{"ctx" => %{"n" => 1}, "hook" => "test.hook", "inv" => "inv_" <> _}}} =
               invoke("scv_echo:000000000001:00000001", %{n: 1})

      key = Runtime.idempotency_key("test.hook", "evt_1", "dpl_1")

      assert {:ok, %{"result" => %{"idem" => ^key}}} =
               Runtime.invoke(
                 "scv_echo:000000000001:00000001",
                 "test.hook",
                 %{v: 1, env: "env_test", ctx: %{}},
                 deadline_ms: 2_000,
                 trigger_id: "evt_1",
                 deployment_id: "dpl_1"
               )

      assert {:ok, %{"error" => %{"message" => "boom"}}} =
               invoke("scv_throw:000000000001:00000001")

      assert {:error, %{code: :script_load_error}} = invoke("scv_nope:000000000001:00000001")

      assert {:error, %{code: :script_timeout}} =
               invoke("scv_sleep:000000000001:00000001", %{}, 50)

      assert {:error, %{code: :invalid_input}} =
               invoke("scv_echo:000000000001:00000001", %{s: String.duplicate("x", 300_000)})
    end

    test "a runaway is killed within budget and restarted while the other process keeps serving",
         %{dir: dir} do
      start_runtime(dir, procs: 2)
      loop = "scv_loop:000000000002:00000001"

      # the deadline runs from the invoke; t0 from the bundle fetch, so a slow cold load cannot eat the budget
      runaway = Task.async(fn -> invoke(loop, %{}, 1_000) end)
      assert_receive {:bundle, ^loop}, 5_000
      t0 = System.monotonic_time(:millisecond)

      # the stuck process holds one in-flight call, so the router sends these to the other one
      for i <- 1..5,
          do:
            assert(
              {:ok, %{"result" => %{"ctx" => %{"i" => ^i}}}} =
                invoke("scv_echo:000000000002:00000001", %{i: i})
            )

      assert_receive {[:ket, :scripts, :watchdog, :kill], %{invocations: 1},
                      %{version_keys: [^loop], n: n}},
                     7_000

      # S7 (1 s on the reference runner); here deadline + tick + grace + ping + a margin for a loaded runner
      assert System.monotonic_time(:millisecond) - t0 <= 1_000 + 100 + 100 + 500 + 5_000
      assert {:error, %{code: :script_killed}} = Task.await(runaway)
      assert_receive {[:ket, :scripts, :proc, :ready], _, %{n: ^n}}, 5_000
      assert {:ok, _} = invoke("scv_echo:000000000002:00000001", %{i: 6})
    end

    test "with one process the node is healthy again after the kill", %{dir: dir} do
      start_runtime(dir, procs: 1)
      checks = Ket.Health.checks() ++ [workerd: &Runtime.check/0]
      assert {true, _} = Ket.Health.ready(checks)
      loop = "scv_loop:000000000003:00000001"
      assert {:error, %{code: :script_killed}} = invoke(loop, %{}, 1_000)
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
      assert {true, %{workerd: :ok}} = Ket.Health.ready(checks)
      assert {:ok, _} = invoke("scv_echo:000000000003:00000001")
    end

    test "a process dying mid-call fails the call as crashed and is restarted", %{dir: dir} do
      start_runtime(dir, procs: 1)
      key = "scv_sleep:000000000004:00000001"
      call = Task.async(fn -> invoke(key, %{}, 30_000) end)
      assert_receive {:bundle, ^key}, 5_000
      kill_workerd()
      assert {:error, %{code: :script_crashed}} = Task.await(call)
      assert_receive {[:ket, :scripts, :proc, :down], _, _}, 5_000
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
      # alone in flight: blamed
      assert :ets.info(:ket_wd_suspects, :size) == 1
    end

    test "a crash with two versions in flight does not blame both", %{dir: dir} do
      start_runtime(dir, procs: 1)
      keys = for i <- 7..8, do: "scv_sleep:00000000000#{i}:00000001"
      calls = for k <- keys, do: Task.async(fn -> invoke(k, %{}, 30_000) end)
      for k <- keys, do: assert_receive({:bundle, ^k}, 5_000)
      kill_workerd()
      for c <- calls, do: assert({:error, %{code: :script_crashed}} = Task.await(c))
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
      assert :ets.info(:ket_wd_suspects, :size) <= 1
    end

    test "a version killed 3 times is quarantined and no longer dispatched", %{dir: dir} do
      start_runtime(dir, procs: 1)
      loop = "scv_loop:000000000005:00000001"

      for _ <- 1..3 do
        # a deadline over the cold bundle load: a 504 before the loop starts would leave it running unblamed
        assert {:error, %{code: :script_killed}} = invoke(loop, %{}, 1_000)
        assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
      end

      assert_received {[:ket, :scripts, :quarantine], %{points: 3}, %{version_key: ^loop}}
      assert [{^loop, _}] = Runtime.quarantined()
      assert {:error, %{code: :script_quarantined}} = invoke(loop, %{}, 100)
      assert {:ok, _} = invoke("scv_echo:000000000005:00000001")

      Runtime.release(loop)
      assert Runtime.quarantined() == []
    end
  end

  describe "under cgroup limits" do
    @describetag :workerd
    @describetag :cgroup

    setup :workerd_env

    test "limits are applied and an OOM kills and restarts the process", %{dir: dir} do
      start_runtime(dir, procs: 1, memory_max: 256 * 1024 * 1024, mode: "process")
      [{_, pid, _, _, :ready, _}] = :ets.lookup(:ket_wd_procs, {:default, 0})
      daemon = :sys.get_state(pid).daemon
      assert MuonTrap.Daemon.cgget(daemon, "memory.max") == {:ok, "268435456\n"}
      assert MuonTrap.Daemon.cgget(daemon, "pids.max") == {:ok, "64\n"}
      assert {:error, %{code: code}} = invoke("scv_oom:000000000006:00000001", %{}, 5_000)
      assert code in [:script_crashed, :script_killed]
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
    end
  end

  # os_pid is the muontrap wrapper; kill its workerd child as an OOM kill would
  defp kill_workerd do
    [{_, pid, _, _, :ready, _}] = :ets.lookup(:ket_wd_procs, {:default, 0})
    muontrap = MuonTrap.Daemon.os_pid(:sys.get_state(pid).daemon)
    workerd = File.read!("/proc/#{muontrap}/task/#{muontrap}/children") |> String.trim()
    {_, 0} = System.cmd("sh", ["-c", "kill -9 \"$0\"", workerd])
  end

  defp workerd_env(_) do
    dir = Path.join(System.tmp_dir!(), "ket-rt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    Application.put_env(:ket, Ket.Scripts.Bridge, bundle_source: ScriptsBridge)
    on_exit(fn -> Application.delete_env(:ket, Ket.Scripts.Bridge) end)
    me = self()
    id = make_ref()

    :telemetry.attach_many(
      id,
      [[:ket, :scripts, :bridge, :bundle] | @events],
      fn
        [:ket, :scripts, :bridge, :bundle], _, %{key: key}, _ -> send(me, {:bundle, key})
        e, m, meta, _ -> send(me, {e, m, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{dir: dir}
  end

  defp invoke(key, ctx \\ %{}, deadline_ms \\ 2_000),
    do:
      Runtime.invoke(key, "test.hook", %{v: 1, env: "env_test", ctx: ctx, config: %{v: 1}},
        deadline_ms: deadline_ms
      )

  defp start_runtime(dir, opts) do
    default_mode = if System.get_env("KET_TEST_CGROUP") == "1", do: "process", else: "nocgroup"

    env =
      %{
        "KET_WORKERD_PROCS" => to_string(opts[:procs]),
        "KET_SCRIPTS_SANDBOX_PROCS" => "0",
        "KET_WORKERD_MODE" => opts[:mode] || default_mode
      }
      |> Map.merge(
        if m = opts[:memory_max], do: %{"KET_WORKERD_MEMORY_MAX" => to_string(m)}, else: %{}
      )
      |> Map.merge(Map.take(System.get_env(), ["KET_WORKERD_BIN"]))

    {:ok, boot} = Ket.Config.from_env(env)
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    for _ <- 1..opts[:procs], do: assert_receive({[:ket, :scripts, :proc, :ready], _, _}, 10_000)
  end
end
