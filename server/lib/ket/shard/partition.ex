defmodule Ket.Shard.Partition do
  @moduledoc false
  # One of 256 per node: owns ETS rows `{key, state, db_version, touched}` and runs every op on them in order.
  # Loads run in a monitored process (release round + store read) so the partition never blocks on another node.
  # Clean keys are evicted when idle or over the per-partition cap (see `evict/2`).
  #
  # Jobs (03 §6.3 lanes): an op may return `{reply, state, jobs}`, `jobs` a list of `{:lane, mfa}` / `{:spawn, mfa}`.
  # They start only once the state the op wrote is committed (so a replay after a crash or handoff sees what the op
  # recorded), or after @commit_wait_ms when the store is slow (fail-open). `:lane` jobs of a key run one at a time
  # in op order, at most @lane_max queued per key; `:spawn` jobs start at once, unordered. A job `{m, f, a}` runs as
  # `apply(m, f, [:run | a])` in its own process (the partition never waits on it); a job that will not run is told
  # inline, `apply(m, f, [{:dropped, reason} | a])`, reason `:shed` (lane full) or `:moved` (the key left this
  # owner before the job started, or a newer owner wrote the key). Lanes are memory only: a crash loses them.
  use GenServer
  require Logger

  alias Ket.Shard
  alias Ket.Shard.{Flusher, State}

  @flush_ms 50
  @flush_keys 500
  @idem_keep 64
  @max_queue 10_000
  @release_ms 2_000
  @drain_ms 4_000
  @default_ttl 5_000
  @lane_max 64
  @commit_wait_ms 250
  @hold_flush_ms 10
  @slow_log_ms 5_000

  def start_link({i, store, limits}),
    do: GenServer.start_link(__MODULE__, {i, store, limits}, name: Shard.name(i))

  @impl true
  def init({i, store, limits}) do
    Process.flag(:trap_exit, true)
    table = :ets.new(Shard.name(i), [:set, :named_table, :protected, read_concurrency: true])
    Process.send_after(self(), :sweep, limits.sweep_ms)

    {:ok,
     %{
       i: i,
       store: store,
       limits: limits,
       table: table,
       dirty: MapSet.new(),
       waiting: [],
       timer: nil,
       loading: %{},
       refs: %{},
       # jobs: key => {running monitor ref | nil, queue of {token, mfa}}; token => {key, spawn mfas} until committed
       lanes: %{},
       lane_refs: %{},
       held: %{},
       slow_logged: nil
     }}
  end

  @impl true
  def handle_call({:run, key, op, opts}, from, s), do: {:noreply, route(s, key, {from, op, opts})}

  # another node is about to load `key`: hand over what we have, acknowledged once committed
  def handle_call({:release, key}, from, s) do
    s =
      s
      |> discard_loading(key)
      |> drop_lane(key)
      |> flush([{from, :ok, nil, Flusher.deadline(@release_ms)}])

    :ets.delete(s.table, key)
    {:noreply, s}
  end

  def handle_call(:drain, from, s),
    do: {:noreply, flush(s, [{from, :ok, nil, Flusher.deadline(@drain_ms)}])}

  @impl true
  def handle_cast({:run, key, op, opts}, s), do: {:noreply, route(s, key, {nil, op, opts})}

  @impl true
  def handle_info(:flush, s), do: {:noreply, flush(s, [])}

  def handle_info(:sweep, s) do
    Process.send_after(self(), :sweep, s.limits.sweep_ms)
    {:noreply, evict(s, s.limits.max_keys)}
  end

  def handle_info(:ring_changed, s) do
    me = node()

    moved =
      :ets.foldl(
        fn {key, _, _, _}, acc -> if Shard.owner(key) == me, do: acc, else: [key | acc] end,
        [],
        s.table
      )

    s = flush(s, [])
    Enum.each(moved, &:ets.delete(s.table, &1))

    s =
      s.lanes
      |> Map.keys()
      |> Enum.reject(&(Shard.owner(&1) == me))
      |> Enum.reduce(s, &drop_lane(&2, &1))

    s =
      s.loading
      |> Map.keys()
      |> Enum.reject(&(Shard.owner(&1) == me))
      |> Enum.reduce(s, &discard_loading(&2, &1))

    {:noreply, s}
  end

  # the store holds a newer version (another owner wrote it): our copy is stale, reload on next use
  def handle_info({:conflict, key}, s) do
    :ets.delete(s.table, key)
    {stale, waiting} = Enum.split_with(s.waiting, fn {_, _, k, _} -> k == key end)
    Enum.each(stale, fn {from, _, _, _} -> reply(from, {:moved, nil}) end)
    {:noreply, %{s | dirty: MapSet.delete(s.dirty, key), waiting: waiting}}
  end

  # the commit of a job-carrying op: its jobs may start (a conflict means a newer owner has the key)
  def handle_info({{:ket_jobs, token}, answer}, s) do
    case Map.pop(s.held, token) do
      {nil, _} -> {:noreply, s}
      {{key, spawns}, held} -> {:noreply, settle(%{s | held: held}, key, token, spawns, answer)}
    end
  end

  # the store did not confirm in time: start anyway (availability over the crash window)
  def handle_info({:ket_jobs_timeout, token}, s) do
    case Map.pop(s.held, token) do
      {nil, _} ->
        {:noreply, s}

      {{key, spawns}, held} ->
        s = log_slow(s)
        {:noreply, settle(%{s | held: held}, key, token, spawns, :committed)}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _reason}, %{lane_refs: lane_refs} = s)
      when is_map_key(lane_refs, ref) do
    {key, lane_refs} = Map.pop(lane_refs, ref)
    {_, q} = Map.fetch!(s.lanes, key)
    {:noreply, advance(%{s | lane_refs: lane_refs, lanes: Map.put(s.lanes, key, {nil, q})}, key)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, s) do
    {key, refs} = Map.pop(s.refs, ref)
    s = %{s | refs: refs}

    case s.loading do
      %{^key => {^ref, queue}} ->
        {:noreply, loaded(%{s | loading: Map.delete(s.loading, key)}, key, queue, reason)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  # once per @slow_log_ms per partition: a store stall would otherwise log once per job-carrying op
  defp log_slow(%{slow_logged: at} = s) do
    if at == nil or now() - at >= @slow_log_ms do
      Logger.warning("ket shard partition #{s.i}: commit slow, starting jobs uncommitted")
      %{s | slow_logged: now()}
    else
      s
    end
  end

  @impl true
  def terminate(_, s) do
    final_flush(s)

    # after the final commit: accepted spawn jobs still start (they outlive us), queued lane entries are lost
    for {_, {_, spawns}} <- s.held, mfa <- spawns, do: start_job(mfa)
    _ = Enum.reduce(Map.keys(s.lanes), s, &drop_lane(&2, &1))
    :ok
  end

  defp final_flush(s) do
    {entries, waiting, _} = take_dirty(s)

    cond do
      entries == [] and waiting == [] -> :ok
      # the store is already failing: hand over without waiting, so the shutdown drain stays bounded overall
      Flusher.failing?() -> Flusher.write(s.i, entries, waiting)
      true -> Flusher.write_sync(s.i, entries, waiting, @drain_ms)
    end
  catch
    :exit, reason ->
      Logger.error("ket shard partition #{s.i}: final flush failed: #{inspect(reason)}")
  end

  defp route(s, key, {from, _, _} = req) do
    owner = Shard.owner(key)

    cond do
      overloaded?() ->
        reply(from, {:reply, {:error, Ket.Error.new(:unavailable, "shard partition overloaded")}})
        s

      owner != node() ->
        reply(from, {:moved, owner})
        s

      Map.has_key?(s.loading, key) ->
        %{s | loading: Map.update!(s.loading, key, fn {ref, q} -> {ref, [req | q]} end)}

      true ->
        case :ets.lookup(s.table, key) do
          [{^key, state, version, _}] -> exec(s, key, state, version, req)
          [] -> load(s, key, req)
        end
    end
  end

  defp exec(s, key, state, version, {from, op, opts}) do
    idem = opts[:idem]

    case idem && replay(state, idem) do
      {_, reply} -> respond(s, key, from, reply, opts)
      _ -> apply_op(s, key, state, version, from, op, opts)
    end
  end

  defp replay(state, idem) do
    List.keyfind(Map.get(state, :i, []), idem, 0) || List.keyfind(Map.get(state, :k, []), idem, 0)
  end

  defp apply_op(s, key, state, version, from, {m, f, a}, opts) do
    case run_op(m, f, a, state) do
      {:ok, {reply, new, jobs}} ->
        new = remember(new, opts[:idem], reply, opts[:keep])
        :ets.insert(s.table, {key, new, version, now()})

        s =
          if State.persisted(new) == State.persisted(state), do: s, else: mark_dirty(s, key)

        s |> hold(key, jobs) |> respond(key, from, reply, opts)

      :error ->
        reply(from, {:reply, {:error, Ket.Error.new(:internal, "shard operation failed")}})
        s
    end
  end

  # a failing op (raise, throw or exit) leaves the state as it was; the log names the op, never its arguments or values
  defp run_op(m, f, a, state) do
    case apply(m, f, [state | a]) do
      {reply, new} -> {:ok, {reply, new, []}}
      {reply, new, jobs} when is_list(jobs) -> {:ok, {reply, new, jobs}}
    end
  catch
    kind, reason ->
      what =
        if kind == :error, do: inspect(Exception.normalize(:error, reason).__struct__), else: kind

      Logger.error("ket shard: op #{inspect(m)}.#{f}/#{length(a) + 1} failed (#{kind}: #{what})")
      :error
  end

  defp remember(state, nil, _, _), do: state

  # pinned replies live outside the cap until `State.forget/2`
  defp remember(state, idem, reply, true),
    do: Map.put(state, :k, [{idem, reply} | Map.get(state, :k, [])])

  defp remember(state, idem, reply, _),
    do: Map.put(state, :i, Enum.take([{idem, reply} | Map.get(state, :i, [])], @idem_keep))

  # a durable caller waits until the flusher has committed everything handed over so far, its key included (also
  # an idem replay, whose first write may still be in flight); the waiter expires with the caller's deadline
  defp respond(s, key, from, reply, opts) do
    if opts[:durable] do
      deadline = Flusher.deadline(opts[:ttl] || @default_ttl)
      schedule(%{s | waiting: [{from, {:reply, reply}, key, deadline} | s.waiting]}, 0)
    else
      reply(from, {:reply, reply})
      s
    end
  end

  defp mark_dirty(s, key) do
    s = %{s | dirty: MapSet.put(s.dirty, key)}
    schedule(s, if(MapSet.size(s.dirty) >= @flush_keys, do: 0, else: @flush_ms))
  end

  defp schedule(%{timer: :now} = s, _), do: s

  defp schedule(s, 0) do
    if s.timer, do: Process.cancel_timer(s.timer)
    send(self(), :flush)
    %{s | timer: :now}
  end

  defp schedule(%{timer: nil} = s, ms), do: %{s | timer: Process.send_after(self(), :flush, ms)}
  defp schedule(s, _), do: s

  # like `schedule/2`, but brings a later pending flush forward to `ms` (a stale :flush message is harmless)
  defp schedule_within(%{timer: t} = s, ms) when is_reference(t) do
    case Process.read_timer(t) do
      left when is_integer(left) and left <= ms ->
        s

      _ ->
        Process.cancel_timer(t)
        %{s | timer: Process.send_after(self(), :flush, ms)}
    end
  end

  defp schedule_within(s, ms), do: schedule(s, ms)

  # hands every dirty key and waiter to the flusher, which replies to the waiters after the commit
  defp flush(s, extra) do
    {entries, waiting, s} = take_dirty(%{s | waiting: extra ++ s.waiting})
    if entries != [] or waiting != [], do: Flusher.write(s.i, entries, waiting)
    s
  end

  defp take_dirty(s) do
    entries =
      for key <- s.dirty, [{^key, state, version, _}] <- [:ets.lookup(s.table, key)] do
        :ets.update_element(s.table, key, {3, version + 1})
        {key, State.persisted(state), version, version + 1}
      end

    if is_reference(s.timer), do: Process.cancel_timer(s.timer)
    {entries, s.waiting, %{s | dirty: MapSet.new(), waiting: [], timer: nil}}
  end

  defp load(s, key, {_, _, opts} = req) do
    %{i: i, store: store} = s
    nodes = release_targets(Keyword.get(opts, :view, []))
    {_, ref} = spawn_monitor(fn -> exit({:shard_load, fetch(i, store, key, nodes)}) end)
    %{s | loading: Map.put(s.loading, key, {ref, [req]}), refs: Map.put(s.refs, ref, key)}
  end

  # the state members this node and the caller see, plus nodes that left the group lately (still draining)
  defp release_targets(view),
    do: Enum.uniq(Ket.Cluster.members(:state) ++ view ++ Shard.Member.recently_left()) -- [node()]

  # every other holder commits and drops the key, our own flusher commits what we dropped earlier, then read
  defp fetch(i, {mod, arg}, key, nodes) do
    with :ok <- release_elsewhere(i, key, nodes),
         :ok <- Flusher.sync(@release_ms) do
      mod.load(arg, key)
    end
  end

  defp release_elsewhere(i, key, nodes) do
    deadline = System.monotonic_time(:millisecond) + @release_ms

    nodes
    |> Enum.map(&:gen_server.send_request({Shard.name(i), &1}, {:release, key}))
    |> Enum.reduce(:ok, fn req, acc ->
      case :gen_server.receive_response(req, {:abs, deadline}) do
        {:reply, :ok} -> acc
        # no shard there, or gone (its memory with it)
        {:error, {reason, _}} when reason in [:noproc, :noconnection] -> acc
        {:error, {{:nodedown, _}, _}} -> acc
        other -> {:error, {:release, other}}
      end
    end)
  end

  defp loaded(s, key, queue, {:shard_load, {:ok, {state, version}}}) do
    if Shard.owner(key) == node() do
      :ets.insert(s.table, {key, state, version, now()})

      s =
        if :ets.info(s.table, :size) > s.limits.max_keys, do: evict(s, trim_to(s.limits)), else: s

      queue |> Enum.reverse() |> Enum.reduce(s, &route(&2, key, &1))
    else
      retry_all(s, queue)
    end
  end

  defp loaded(s, _key, queue, reason) do
    Logger.warning("ket shard partition #{s.i}: load failed: #{inspect(reason)}")
    retry_all(s, queue)
  end

  defp discard_loading(s, key) do
    case Map.pop(s.loading, key) do
      {nil, _} -> s
      {{_ref, queue}, loading} -> retry_all(%{s | loading: loading}, queue)
    end
  end

  defp retry_all(s, queue) do
    Enum.each(queue, fn {from, _, _} -> reply(from, {:moved, nil}) end)
    s
  end

  # --- jobs and lanes (see the moduledoc) ------------------------------------------------------------------------

  defp hold(s, _key, []), do: s

  defp hold(s, key, jobs) do
    token = make_ref()
    {running, q} = Map.get(s.lanes, key, {nil, :queue.new()})

    q =
      Enum.reduce(for({:lane, mfa} <- jobs, do: mfa), q, fn mfa, q ->
        if :queue.len(q) >= @lane_max do
          drop_job(mfa, :shed)
          q
        else
          :queue.in({token, mfa}, q)
        end
      end)

    # the flusher answers this waiter once the key's state (written by the op) is committed
    waiter = {{self(), {:ket_jobs, token}}, :committed, key, Flusher.deadline(@commit_wait_ms)}
    Process.send_after(self(), {:ket_jobs_timeout, token}, @commit_wait_ms)

    lanes =
      if :queue.is_empty(q) and running == nil,
        do: s.lanes,
        else: Map.put(s.lanes, key, {running, q})

    spawns = for {:spawn, mfa} <- jobs, do: mfa
    held = Map.put(s.held, token, {key, spawns})

    # a short deadline instead of an immediate flush, so the commits of busy partitions still coalesce
    schedule_within(
      %{s | lanes: lanes, held: held, waiting: [waiter | s.waiting]},
      @hold_flush_ms
    )
  end

  defp settle(s, key, token, spawns, {:moved, _}) do
    Enum.each(spawns, &drop_job(&1, :moved))

    case Map.fetch(s.lanes, key) do
      {:ok, {running, q}} ->
        {gone, kept} = q |> :queue.to_list() |> Enum.split_with(&(elem(&1, 0) == token))
        Enum.each(gone, fn {_, mfa} -> drop_job(mfa, :moved) end)
        advance(%{s | lanes: Map.put(s.lanes, key, {running, :queue.from_list(kept)})}, key)

      :error ->
        s
    end
  end

  defp settle(s, key, _token, spawns, _committed) do
    Enum.each(spawns, &start_job/1)
    advance(s, key)
  end

  # starts the lane head of `key` when nothing runs and the head's op is committed; forgets an empty lane
  defp advance(s, key) do
    case Map.fetch(s.lanes, key) do
      {:ok, {nil, q}} -> start_head(s, key, q)
      _ -> s
    end
  end

  defp start_head(s, key, q) do
    case :queue.peek(q) do
      :empty ->
        %{s | lanes: Map.delete(s.lanes, key)}

      {:value, {token, mfa}} when not is_map_key(s.held, token) ->
        ref = start_job(mfa)
        lanes = Map.put(s.lanes, key, {ref, :queue.drop(q)})
        %{s | lanes: lanes, lane_refs: Map.put(s.lane_refs, ref, key)}

      _uncommitted ->
        s
    end
  end

  # the key left this owner: its queued (not running) lane entries are lost (03 §6.3)
  defp drop_lane(s, key) do
    case Map.fetch(s.lanes, key) do
      {:ok, {running, q}} ->
        q |> :queue.to_list() |> Enum.each(fn {_, mfa} -> drop_job(mfa, :moved) end)

        lanes =
          if running,
            do: Map.put(s.lanes, key, {running, :queue.new()}),
            else: Map.delete(s.lanes, key)

        %{s | lanes: lanes}

      :error ->
        s
    end
  end

  defp start_job({m, f, a}) do
    {_pid, ref} = spawn_monitor(fn -> apply(m, f, [:run | a]) end)
    ref
  end

  # runs in the partition: the job's own notice (a message to its caller), so a failure is only logged
  defp drop_job({m, f, a}, reason) do
    apply(m, f, [{:dropped, reason} | a])
  catch
    kind, _ -> Logger.error("ket shard: dropped-job notice #{inspect(m)}.#{f} failed (#{kind})")
  end

  # Drops clean keys idle past the TTL, then the least recently used clean keys above `max`. A dirty key, a key with a
  # durable waiter and one being loaded are never dropped. (Local reads that skip the partition do not count as use.)
  defp evict(s, max) do
    now = now()

    busy =
      s.waiting
      |> MapSet.new(&elem(&1, 2))
      |> MapSet.union(s.dirty)
      |> MapSet.union(MapSet.new(Map.keys(s.loading)))

    clean =
      for {key, touched} <-
            :ets.select(s.table, [{{:"$1", :_, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}]),
          not MapSet.member?(busy, key),
          do: {key, touched}

    {idle, live} = Enum.split_with(clean, fn {_, t} -> now - t >= s.limits.idle_ttl_ms end)
    Enum.each(idle, fn {key, _} -> :ets.delete(s.table, key) end)

    live
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.take(max(:ets.info(s.table, :size) - max, 0))
    |> Enum.each(fn {key, _} -> :ets.delete(s.table, key) end)

    s
  end

  # evict in a batch (to 90% of the cap) so a full table does not scan on every load
  defp trim_to(limits), do: div(limits.max_keys * 9, 10)

  defp now, do: System.monotonic_time(:millisecond)

  defp reply(nil, _), do: :ok
  defp reply(from, msg), do: GenServer.reply(from, msg)

  defp overloaded? do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)
    n > @max_queue
  end
end
