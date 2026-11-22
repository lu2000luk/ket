defmodule Ket.AI.Budgets.Concurrency do
  @moduledoc """
  Owner of the per-node limit state of `Ket.AI.Budgets` (04 §10.2, §10.3):

    * ETS `:ket_ai_limits` (set): rolling-minute rpm/tpm buckets, in-flight counters, strict budget reservations,
      alert marks, the cohort membership cache and `{:nodes, n}`, the `ai` node count each node divides limits by
      (refreshed every `sweep_ms`, 10 s);
    * ETS `:ket_ai_inflight` (bag) `{pid, counter_key}`: the request processes holding a concurrency slot. A
      request releases its slots itself (`Ket.AI.Budgets.release/1` in an `after`); this process monitors every
      holder, so a crashed request gives its slots back too.

  The sweep also drops buckets older than two minutes, empty counters and reservations, cohort entries older than
  `cohort_drop_ms` (1 h; after `cohort_ttl_ms`, 60 s, the stale value is served while it is looked up again) and
  alert marks and counts whose budget window has ended.
  """
  use GenServer

  @limits :ket_ai_limits
  @inflight :ket_ai_inflight

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Watches `pid` until it exits, then frees what it still holds."
  @spec watch(pid()) :: :ok
  def watch(pid), do: GenServer.cast(__MODULE__, {:watch, pid})

  @doc "Frees one slot `ck` held by `pid` (once, whoever gets there first)."
  @spec free(pid(), term()) :: :ok
  def free(pid, ck) do
    if :ets.select_delete(@inflight, [{{pid, ck}, [], [true]}]) > 0,
      do: :ets.update_counter(@limits, ck, {2, -1}, {ck, 0})

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Looks `user_id`'s membership of cohort `coh` up in the background (the next check sees it)."
  @spec lookup_cohort(String.t(), String.t() | nil, String.t(), String.t()) :: :ok
  def lookup_cohort(env_id, project_id, coh, user_id),
    do: GenServer.cast(__MODULE__, {:cohort, env_id, project_id, coh, user_id})

  @doc "Runs the sweep now (tests)."
  @spec sweep() :: :ok
  def sweep, do: GenServer.call(__MODULE__, :sweep)

  @impl true
  def init(opts) do
    if :ets.whereis(@limits) == :undefined,
      do:
        :ets.new(@limits, [
          :named_table,
          :public,
          :set,
          write_concurrency: true,
          read_concurrency: true
        ])

    if :ets.whereis(@inflight) == :undefined,
      do: :ets.new(@inflight, [:named_table, :public, :bag, write_concurrency: true])

    :ets.insert(@limits, {:nodes, 1})
    {:ok, tasks} = Task.Supervisor.start_link()
    st = %{opts: opts, mons: %{}, tasks: tasks, pending: MapSet.new()}
    send(self(), :sweep)
    {:ok, st}
  end

  @impl true
  def handle_cast({:watch, pid}, st) do
    if Map.has_key?(st.mons, pid),
      do: {:noreply, st},
      else: {:noreply, %{st | mons: Map.put(st.mons, pid, Process.monitor(pid))}}
  end

  def handle_cast({:cohort, env_id, project_id, coh, user_id} = k, st) do
    if MapSet.member?(st.pending, k) or MapSet.size(st.pending) > 1_000 do
      {:noreply, st}
    else
      me = self()

      Task.Supervisor.start_child(st.tasks, fn ->
        try do
          member =
            case Ket.Cohorts.member?(env_id, project_id, coh, user_id) do
              {:ok, m} -> m
              _ -> false
            end

          :ets.insert(@limits, {{:coh, env_id, coh, user_id}, member, now_ms()})
        after
          # also when the lookup raises: the key must leave `pending` or it is never looked up again
          send(me, {:cohort_done, k})
        end
      end)

      {:noreply, %{st | pending: MapSet.put(st.pending, k)}}
    end
  end

  @impl true
  def handle_call(:sweep, _from, st), do: {:reply, :ok, do_sweep(st)}

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _}, st) do
    for {^pid, ck} <- :ets.lookup(@inflight, pid), do: free(pid, ck)
    {:noreply, %{st | mons: Map.delete(st.mons, pid)}}
  end

  def handle_info({:cohort_done, k}, st),
    do: {:noreply, %{st | pending: MapSet.delete(st.pending, k)}}

  def handle_info(:sweep, st) do
    Process.send_after(self(), :sweep, opt(st, :sweep_ms, 10_000))
    {:noreply, do_sweep(st)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp do_sweep(st) do
    :ets.insert(@limits, {:nodes, max(length(Ket.Cluster.members(:ai)), 1)})
    minute = div(System.os_time(:second), 60) * 60
    cohorts = now_ms() - opt(st, :cohort_drop_ms, 3_600_000)
    now = System.os_time(:second)

    :ets.select_delete(@limits, [
      {{{:rate, :_, :_, :_, :_, :"$1"}, :_}, [{:<, :"$1", minute - 60}], [true]},
      {{{:conc, :_, :_, :_}, :"$1"}, [{:"=<", :"$1", 0}], [true]},
      {{{:rsv, :_, :_, :_}, :"$1", :"$2"}, [{:"=<", :"$1", 0}, {:"=<", :"$2", 0}], [true]},
      {{{:coh, :_, :_, :_}, :_, :"$1"}, [{:<, :"$1", cohorts}], [true]},
      {{{:alert, :_, :_, :_, :_}, :"$1"}, [{:"=<", :"$1", now}], [true]},
      {{{:alertn, :_, :_}, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}
    ])

    st
  end

  defp opt(st, k, default),
    do:
      Keyword.get(st.opts, k) ||
        Keyword.get(Application.get_env(:ket, __MODULE__, []), k, default)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
