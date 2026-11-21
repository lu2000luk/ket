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

  describe "with workerd" do
    @describetag :workerd

    setup :workerd_env

    test "starts the configured number of processes and serves invokes", %{dir: dir} do
      start_runtime(dir, procs: 2)
      assert Runtime.check() == :ok

      assert {:ok,
              %{"result" => %{"ctx" => %{"n" => 1}, "hook" => "test.hook", "inv" => "inv_" <> _}}} =
               invoke("scv_echo:000000000001:00000001", %{n: 1})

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
      t0 = System.monotonic_time(:millisecond)
      runaway = Task.async(fn -> invoke(loop, %{}, 100) end)
      assert_receive {:bundle, ^loop}, 5_000

      # the stuck process holds one in-flight call, so the router sends these to the other one
      for i <- 1..5,
          do:
            assert(
              {:ok, %{"result" => %{"ctx" => %{"i" => ^i}}}} =
                invoke("scv_echo:000000000002:00000001", %{i: i})
            )

      assert_receive {[:ket, :scripts, :watchdog, :kill], %{invocations: 1},
                      %{version_keys: [^loop], n: n}},
                     3_000

      # S7: killed within 1 s of the invocation passing its deadline
      assert System.monotonic_time(:millisecond) - t0 <= 100 + 1_000
      assert {:error, %{code: :script_killed}} = Task.await(runaway)
      assert_receive {[:ket, :scripts, :proc, :ready], _, %{n: ^n}}, 5_000
      assert {:ok, _} = invoke("scv_echo:000000000002:00000001", %{i: 6})
    end

    test "with one process the node is healthy again after the kill", %{dir: dir} do
      start_runtime(dir, procs: 1)
      checks = Ket.Health.checks() ++ [workerd: &Runtime.check/0]
      assert {true, _} = Ket.Health.ready(checks)
      loop = "scv_loop:000000000003:00000001"
      assert {:error, %{code: :script_killed}} = invoke(loop, %{}, 100)
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
      assert {true, %{workerd: :ok}} = Ket.Health.ready(checks)
      assert {:ok, _} = invoke("scv_echo:000000000003:00000001")
    end

    test "a process dying mid-call fails the call as crashed and is restarted", %{dir: dir} do
      start_runtime(dir, procs: 1)
      key = "scv_sleep:000000000004:00000001"
      call = Task.async(fn -> invoke(key, %{}, 30_000) end)
      assert_receive {:bundle, ^key}, 5_000
      [{_, pid, _, _, :ready, _}] = :ets.lookup(:ket_wd_procs, {:default, 0})
      # os_pid is the muontrap wrapper; kill its workerd child as an OOM kill would
      muontrap = MuonTrap.Daemon.os_pid(:sys.get_state(pid).daemon)
      workerd = File.read!("/proc/#{muontrap}/task/#{muontrap}/children") |> String.trim()
      {_, 0} = System.cmd("sh", ["-c", "kill -9 \"$0\"", workerd])
      assert {:error, %{code: :script_crashed}} = Task.await(call)
      assert_receive {[:ket, :scripts, :proc, :down], _, _}, 5_000
      assert_receive {[:ket, :scripts, :proc, :ready], _, _}, 5_000
    end

    test "a version killed 3 times is quarantined and no longer dispatched", %{dir: dir} do
      start_runtime(dir, procs: 1)
      loop = "scv_loop:000000000005:00000001"

      for _ <- 1..3 do
        assert {:error, %{code: :script_killed}} = invoke(loop, %{}, 100)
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

  defp workerd_env(_) do
    dir = Path.join(System.tmp_dir!(), "ket-rt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    start_supervised!({ScriptsBridge, Path.join(dir, "bridge.sock")})
    Process.register(self(), ScriptsBridge)
    me = self()
    id = make_ref()
    :telemetry.attach_many(id, @events, fn e, m, meta, _ -> send(me, {e, m, meta}) end, nil)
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
