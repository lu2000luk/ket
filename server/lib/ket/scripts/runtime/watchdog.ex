defmodule Ket.Scripts.Runtime.Watchdog do
  @moduledoc """
  Runaway detection and quarantine (03 §3.4). Owns the runtime's ETS tables.

  Every 100 ms: invocations past `deadline + 100 ms` → `GET /health` on their process with a 500 ms timeout (the host
  answers it on the event loop a CPU-bound isolate blocks). On failure: the process is marked `:dead` (the router
  stops picking it at once), its in-flight calls are marked `:killed`, each in-flight version gets a suspicion point
  and `Proc` kills the cgroup and restarts. A version with 3 points within 10 min is quarantined. A point is keyed
  by `{version_key, boot}`, so one process death counts once per version however many of its calls were in flight.
  """
  use GenServer

  alias Ket.Scripts.Runtime
  alias Ket.Scripts.Runtime.Proc

  require Logger

  @procs :ket_wd_procs
  @inflight :ket_inflight
  @suspects :ket_wd_suspects
  @quarantine :ket_wd_quarantine
  @tick_ms 100
  @grace_ms 100
  @ping_ms 500
  @window_ms 600_000
  @points 3

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    # :ket_wd_cfg_sent: config by reference (03 §4.3), read and written by Ket.Scripts.Runtime.invoke/4
    for t <- [@procs, @inflight, @suspects, @quarantine, :ket_wd_cfg_sent],
        do:
          :ets.new(t, [
            :set,
            :public,
            :named_table,
            read_concurrency: true,
            write_concurrency: true
          ])

    Process.send_after(self(), :tick, @tick_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, state) do
    now = Runtime.now_ms()

    @inflight
    |> :ets.select([
      {{:_, :"$1", :"$2", :"$3", :_, :running}, [{:<, :"$3", now - @grace_ms}],
       [{{:"$1", :"$2"}}]}
    ])
    |> Enum.uniq()
    |> Task.async_stream(&check/1, timeout: @ping_ms + 1_000, on_timeout: :kill_task)
    |> Stream.run()

    # finished invocations past their tail (03 §5.3)
    :ets.select_delete(@inflight, [
      {{:_, :_, :_, :"$1", :_, :finished}, [{:<, :"$1", now - Runtime.tail_ms()}], [true]}
    ])

    :ets.select_delete(@suspects, [{{:_, :"$1"}, [{:<, :"$1", now - @window_ms}], [true]}])
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  defp check({id, boot}) do
    with [{^id, pid, sock, ^boot, :ready, _}] <- :ets.lookup(@procs, id),
         {:error, _} <- Proc.health(sock, @ping_ms),
         # the process may have restarted while we pinged
         [{^id, ^pid, _, ^boot, :ready, _}] <- :ets.lookup(@procs, id) do
      kill(id, pid, boot)
    end
  end

  @doc false
  # Atomic ready -> dead on the exact lifetime: a process that restarted since the ping is left alone.
  def kill(id, pid, boot) do
    ms = [
      {{:"$1", :"$2", :"$3", :"$4", :ready, :"$5"},
       [{:"=:=", :"$1", {:const, id}}, {:"=:=", :"$2", {:const, pid}}, {:"=:=", :"$4", boot}],
       [{{:"$1", :"$2", :"$3", :"$4", :dead, :"$5"}}]}
    ]

    if :ets.select_replace(@procs, ms) == 1, do: do_kill(id, pid, boot), else: :stale
  end

  defp do_kill({pool, n} = id, pid, boot) do
    rows =
      :ets.select(@inflight, [{{:"$1", id, boot, :_, :"$2", :running}, [], [{{:"$1", :"$2"}}]}])

    for {inv, _} <- rows, do: :ets.update_element(@inflight, inv, {6, :killed})
    keys = rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    Logger.error("workerd #{pool}-#{n} unresponsive past an invocation deadline, killing it")

    :telemetry.execute([:ket, :scripts, :watchdog, :kill], %{invocations: length(rows)}, %{
      pool: pool,
      n: n,
      boot: boot,
      version_keys: keys
    })

    Enum.each(keys, &suspect(&1, boot))
    Proc.kill(pid, boot)
  end

  @doc "Adds the suspicion point of `version_key` for process lifetime `boot`; quarantines at #{@points} in 10 min."
  @spec suspect(String.t(), String.t()) :: :ok
  def suspect(version_key, boot) do
    now = Runtime.now_ms()
    :ets.insert_new(@suspects, {{version_key, boot}, now})

    points =
      :ets.select_count(@suspects, [
        {{{version_key, :_}, :"$1"}, [{:>, :"$1", now - @window_ms}], [true]}
      ])

    if points >= @points and
         :ets.insert_new(@quarantine, {version_key, System.system_time(:millisecond)}) do
      Logger.warning("script version #{version_key} quarantined after #{points} kills in 10 min")

      :telemetry.execute([:ket, :scripts, :quarantine], %{points: points}, %{
        version_key: version_key
      })
    end

    :ok
  end

  @doc false
  def forget(version_key) do
    :ets.match_delete(@suspects, {{version_key, :_}, :_})
    :ok
  end
end
