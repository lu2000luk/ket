defmodule Ket.Insights.Async do
  @moduledoc """
  Long queries (02 §10.5): a query that is not done after `wait_ms` (5 s for the REST default) keeps running in a
  task and the caller gets a handle (`qry_…`); the result is fetched with `insights.query_result` /
  `sql.query_result` and the statement stopped with `insights.query_cancel` / `sql.query_cancel`. When it ends,
  `{:query_done, id, status}` goes out on `Ket.PubSub` topic `"query:<id>"` (the dashboard socket topic).

    * The task runs the same code as a synchronous call (same limits, slots, cache and env user), so nothing about
      isolation changes; its ClickHouse query ids start with the handle, which is how progress (`system.processes`:
      rows read of the estimated total, elapsed) is read and how a cancel kills them (`KILL QUERY`).
    * A handle belongs to one env and one kind (`:insights` or `:sql`): any other env or kind gets `not_found`,
      the same as an unknown or expired handle.
    * Results are kept 10 minutes after the query ends, then dropped; at most #{200} handles run or wait per node.
    * Rows live on the node that runs the query; the handle carries a hash of that node's name, and the other nodes
      forward to it (`:erpc`), so a poll may land on any node.
  """
  use GenServer

  alias Ket.Error

  @table :ket_insights_async
  @sup Ket.Insights.AsyncTasks
  @keep_ms 600_000
  @sweep_ms 60_000
  @max_handles 200

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def child_specs, do: [{Task.Supervisor, name: @sup}, __MODULE__]

  @doc """
  Runs `fun.(handle)` and waits up to `wait_ms`: `{:ok, result}` or `{:error, e}` when it is done by then, else
  `{:running, handle}`. `fun` passes the handle on as its request id. `opts`: `:progress` (`fn prefix -> map`)
  and `:kill` (`fn prefix -> any`).
  """
  @spec start(
          String.t(),
          :insights | :sql,
          (String.t() -> {:ok, map} | {:error, Error.t()}),
          non_neg_integer,
          keyword
        ) ::
          {:ok, map} | {:error, Error.t()} | {:running, String.t()}
  def start(env_id, kind, fun, wait_ms, opts \\ []) do
    if running() >= @max_handles do
      {:error,
       %{
         Error.new(:query_concurrency, "too many long-running queries on this node")
         | status: 429
       }}
    else
      id = handle()
      now = System.monotonic_time(:millisecond)

      :ets.insert(
        @table,
        {id, env_id, kind, nil, :running, nil, nil, now, opts[:progress], opts[:kill]}
      )

      task =
        Task.Supervisor.async_nolink(@sup, fn ->
          res = safe(fun, id)
          finish(id, res)
          res
        end)

      :ets.update_element(@table, id, {4, task.pid})

      case Task.yield(task, wait_ms) do
        {:ok, res} ->
          :ets.delete(@table, id)
          res

        nil ->
          Task.ignore(task)
          {:running, id}

        {:exit, _} ->
          :ets.delete(@table, id)
          {:error, Error.new(:internal, "query failed")}
      end
    end
  end

  @doc """
  Opens a handle of `env_id`/`kind` whose result arrives later through `fulfil/2` (a batched dashboard run,
  15 §5.8): `{:ok, id}`, or the per-node cap's error. `attach/2` names the process a cancel stops.
  """
  @spec open(String.t(), :insights | :sql) :: {:ok, String.t()} | {:error, Error.t()}
  def open(env_id, kind) do
    if running() >= @max_handles do
      {:error,
       %{
         Error.new(:query_concurrency, "too many long-running queries on this node")
         | status: 429
       }}
    else
      id = handle()

      :ets.insert(
        @table,
        {id, env_id, kind, nil, :running, nil, nil, System.monotonic_time(:millisecond), nil, nil}
      )

      {:ok, id}
    end
  end

  @doc "Sets the process that computes the open handles `ids` (a cancel stops it; a dead one fails them)."
  @spec attach([String.t()], pid) :: :ok
  def attach(ids, pid) do
    Enum.each(ids, &:ets.update_element(@table, &1, {4, pid}))
  end

  @doc "Delivers the result of an open handle (`{:ok, map}` or `{:error, e}`); a cancelled one stays cancelled."
  @spec fulfil(String.t(), {:ok, map} | {:error, Error.t()}) :: :ok
  def fulfil(id, res) do
    finish(id, res)
    :ok
  end

  @doc "Forgets a handle (its result went back inline)."
  @spec drop(String.t()) :: :ok
  def drop(id) do
    :ets.delete(@table, id)
    :ok
  end

  @doc "Runs `fun` in a task of the handles' supervisor (it outlives the caller)."
  @spec spawn_task((-> any)) :: {:ok, pid}
  def spawn_task(fun), do: Task.Supervisor.start_child(@sup, fun)

  # finished rows are kept for reading and do not count toward the cap
  defp running,
    do: :ets.select_count(@table, [{{:_, :_, :_, :_, :running, :_, :_, :_, :_, :_}, [], [true]}])

  defp safe(fun, id) do
    fun.(id)
  rescue
    _ -> {:error, Error.new(:internal, "query failed")}
  catch
    _, _ -> {:error, Error.new(:internal, "query failed")}
  end

  defp finish(id, res) do
    {status, payload} =
      case res do
        {:ok, r} -> {:done, r}
        {:error, %Error{} = e} -> {:failed, e}
        _ -> {:failed, Error.new(:internal, "query failed")}
      end

    # a cancelled row stays cancelled
    case :ets.lookup(@table, id) do
      [{_, _, _, _, :running, _, _, _, _, _}] ->
        :ets.update_element(@table, id, [
          {5, status},
          {6, payload},
          {7, System.monotonic_time(:millisecond)}
        ])

        Phoenix.PubSub.broadcast(Ket.PubSub, "query:" <> id, {:query_done, id, status})

      _ ->
        :ok
    end
  end

  @doc """
  The handle's state for `env_id`/`kind`: `%{query_id, status: "running" | "done" | "failed" | "cancelled",
  progress, result | error}`.
  """
  @spec get(String.t(), String.t(), :insights | :sql) :: {:ok, map} | {:error, Error.t()}
  def get(id, env_id, kind), do: route(id, :local_get, [id, env_id, kind])

  @doc "Stops a running handle: the task and its ClickHouse statements. Done handles are left as they are."
  @spec cancel(String.t(), String.t(), :insights | :sql) :: {:ok, map} | {:error, Error.t()}
  def cancel(id, env_id, kind), do: route(id, :local_cancel, [id, env_id, kind])

  defp route(id, fun, args) do
    case owner(id) do
      nil -> not_found()
      n when n == node() -> apply(__MODULE__, fun, args)
      n -> rpc(n, fun, args)
    end
  end

  defp rpc(n, fun, args) do
    :erpc.call(n, __MODULE__, fun, args, 5000)
  catch
    _, _ -> {:error, Error.new(:unavailable, "the node running this query is unreachable")}
  end

  @doc false
  def local_get(id, env_id, kind) do
    with {:ok, row} <- row(id, env_id, kind), do: {:ok, view(row)}
  end

  @doc false
  def local_cancel(id, env_id, kind) do
    case row(id, env_id, kind) do
      {:ok, {_, _, _, pid, :running, _, _, _, _, kill}} -> stop(id, pid, kill)
      {:ok, row} -> {:ok, view(row)}
      error -> error
    end
  end

  defp stop(id, pid, kill) do
    if pid, do: Process.exit(pid, :kill)
    if kill, do: Task.start(fn -> kill.(id) end)

    :ets.update_element(@table, id, [
      {5, :cancelled},
      {6, Error.new(:query_cancelled, "query was cancelled")},
      {7, System.monotonic_time(:millisecond)}
    ])

    Phoenix.PubSub.broadcast(Ket.PubSub, "query:" <> id, {:query_done, id, :cancelled})
    {:ok, view(:ets.lookup(@table, id) |> hd())}
  end

  defp row(id, env_id, kind) do
    case :ets.lookup(@table, id) do
      [{_, ^env_id, ^kind, _, _, _, _, _, _, _} = row] -> {:ok, row}
      _ -> not_found()
    end
  end

  defp view({id, _, _, _, :running, _, _, started, progress, _}) do
    %{
      query_id: id,
      status: "running",
      progress:
        Map.merge(
          %{elapsed_ms: System.monotonic_time(:millisecond) - started},
          if(progress, do: progress.(id), else: %{})
        )
    }
  end

  defp view({id, _, _, _, :done, r, _, _, _, _}), do: %{query_id: id, status: "done", result: r}

  defp view({id, _, _, _, status, %Error{} = e, _, _, _, _}),
    do: %{
      query_id: id,
      status: Atom.to_string(status),
      error: %{code: e.code, message: e.message, details: e.details}
    }

  defp not_found, do: {:error, Error.new(:not_found, "query not found")}

  # qry_ + 4 bytes of the node's name hash + 12 random bytes, hex
  defp handle do
    "qry_" <>
      Base.encode16(<<:erlang.phash2(node())::32>> <> :crypto.strong_rand_bytes(12), case: :lower)
  end

  defp owner("qry_" <> <<h::binary-size(8), _::binary-size(24)>>) do
    case Integer.parse(h, 16) do
      {n, ""} -> Enum.find([node() | Node.list()], &(:erlang.phash2(&1) == n))
      _ -> nil
    end
  end

  defp owner(_), do: nil

  @doc "Progress of every statement whose query id starts with `prefix`, read on `conn`."
  @spec ch_progress(term, String.t()) :: map
  def ch_progress(conn, prefix), do: Ket.Analytics.progress(prefix, conn: conn)

  @doc "Kills every statement whose query id starts with `prefix`."
  @spec ch_kill(term, String.t()) :: :ok
  def ch_kill(conn, prefix), do: Ket.Analytics.cancel(prefix, conn: conn, prefix: true)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_dead()
    cutoff = System.monotonic_time(:millisecond) - @keep_ms

    :ets.select_delete(@table, [
      {{:_, :_, :_, :_, :"$1", :_, :"$2", :_, :_, :_},
       [{:andalso, {:"/=", :"$1", :running}, {:<, :"$2", cutoff}}], [true]}
    ])

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @doc false
  # a task killed by an exit signal (a linked crash) never reaches `finish/2`: mark its row failed
  def sweep_dead do
    for [id, pid] <-
          :ets.match(@table, {:"$1", :_, :_, :"$2", :running, :_, :_, :_, :_, :_}),
        is_pid(pid) and not Process.alive?(pid) do
      finish(id, :died)
    end

    :ok
  end
end
