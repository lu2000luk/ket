defmodule Ket.Shard.Partition do
  @moduledoc false
  # One of 256 per node: owns ETS rows `{key, state, db_version}` and runs every op on them in order.
  # Loads run in a monitored process (release round + store read) so the partition never blocks on another node.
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

  def start_link({i, store}),
    do: GenServer.start_link(__MODULE__, {i, store}, name: Shard.name(i))

  @impl true
  def init({i, store}) do
    Process.flag(:trap_exit, true)
    table = :ets.new(Shard.name(i), [:set, :named_table, :protected, read_concurrency: true])

    {:ok,
     %{
       i: i,
       store: store,
       table: table,
       dirty: MapSet.new(),
       waiting: [],
       timer: nil,
       loading: %{},
       refs: %{}
     }}
  end

  @impl true
  def handle_call({:run, key, op, opts}, from, s), do: {:noreply, route(s, key, {from, op, opts})}

  # another node is about to load `key`: hand over what we have, acknowledged once committed
  def handle_call({:release, key}, from, s) do
    s = s |> discard_loading(key) |> flush([{from, :ok, nil}])
    :ets.delete(s.table, key)
    {:noreply, s}
  end

  def handle_call(:drain, from, s), do: {:noreply, flush(s, [{from, :ok, nil}])}

  @impl true
  def handle_cast({:run, key, op, opts}, s), do: {:noreply, route(s, key, {nil, op, opts})}

  @impl true
  def handle_info(:flush, s), do: {:noreply, flush(s, [])}

  def handle_info(:ring_changed, s) do
    me = node()

    moved =
      :ets.foldl(
        fn {key, _, _}, acc -> if Shard.owner(key) == me, do: acc, else: [key | acc] end,
        [],
        s.table
      )

    s = flush(s, [])
    Enum.each(moved, &:ets.delete(s.table, &1))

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
    {stale, waiting} = Enum.split_with(s.waiting, fn {_, _, k} -> k == key end)
    Enum.each(stale, fn {from, _, _} -> reply(from, {:moved, nil}) end)
    {:noreply, %{s | dirty: MapSet.delete(s.dirty, key), waiting: waiting}}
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

  @impl true
  def terminate(_, s) do
    {entries, waiting, _} = take_dirty(s)

    if entries != [] or waiting != [] do
      Flusher.write_sync(s.i, entries, waiting, @drain_ms)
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
          [{^key, state, version}] -> exec(s, key, state, version, req)
          [] -> load(s, key, req)
        end
    end
  end

  defp exec(s, key, state, version, {from, op, opts}) do
    idem = opts[:idem]

    case idem && List.keyfind(Map.get(state, :i, []), idem, 0) do
      {_, reply} -> respond(s, key, from, reply, opts[:durable])
      _ -> apply_op(s, key, state, version, from, op, opts)
    end
  end

  defp apply_op(s, key, state, version, from, {m, f, a}, opts) do
    {reply, new} = apply(m, f, [state | a])
    new = remember(new, opts[:idem], reply)
    :ets.insert(s.table, {key, new, version})

    s =
      if State.persisted(new) == State.persisted(state), do: s, else: mark_dirty(s, key)

    respond(s, key, from, reply, opts[:durable])
  rescue
    # a raising op leaves the state as it was
    e ->
      reply(from, {:reply, {:error, Ket.Error.new(:invalid_input, Exception.message(e))}})
      s
  end

  defp remember(state, nil, _), do: state

  defp remember(state, idem, reply),
    do: Map.put(state, :i, Enum.take([{idem, reply} | Map.get(state, :i, [])], @idem_keep))

  # a durable caller waits until the flusher has committed everything handed over so far, its key included (also
  # an idem replay, whose first write may still be in flight)
  defp respond(s, key, from, reply, durable) do
    if durable do
      schedule(%{s | waiting: [{from, {:reply, reply}, key} | s.waiting]}, 0)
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

  # hands every dirty key and waiter to the flusher, which replies to the waiters after the commit
  defp flush(s, extra) do
    {entries, waiting, s} = take_dirty(%{s | waiting: extra ++ s.waiting})
    if entries != [] or waiting != [], do: Flusher.write(s.i, entries, waiting)
    s
  end

  defp take_dirty(s) do
    entries =
      for key <- s.dirty, [{^key, state, version}] <- [:ets.lookup(s.table, key)] do
        :ets.update_element(s.table, key, {3, version + 1})
        {key, State.persisted(state), version, version + 1}
      end

    if is_reference(s.timer), do: Process.cancel_timer(s.timer)
    {entries, s.waiting, %{s | dirty: MapSet.new(), waiting: [], timer: nil}}
  end

  defp load(s, key, {_, _, opts} = req) do
    %{i: i, store: store} = s
    nodes = Enum.uniq(Node.list() ++ Keyword.get(opts, :view, [])) -- [node()]
    {_, ref} = spawn_monitor(fn -> exit({:shard_load, fetch(i, store, key, nodes)}) end)
    %{s | loading: Map.put(s.loading, key, {ref, [req]}), refs: Map.put(s.refs, ref, key)}
  end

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
      :ets.insert(s.table, {key, state, version})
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

  defp reply(nil, _), do: :ok
  defp reply(from, msg), do: GenServer.reply(from, msg)

  defp overloaded? do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)
    n > @max_queue
  end
end
