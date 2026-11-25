defmodule Ket.Insights.Cache do
  @moduledoc """
  The query result cache and singleflight (02 §10.1, §10.8; 01 §6.5): an L1 Cachex per node holding one
  `%Ket.Query.Result{}` per compiled statement (insights and SQL editor alike).

    * Key (`key/3`): sha256 of the env, the SQL and its bound params without `now`, the env's `config_version`
      and its `overrides_epoch`. The SQL is compiled from the validated AST, so JSON key order and spelled-out
      defaults do not split entries. A range with a relative side also keys on `now` cut to the TTL, so the
      resolved range moves with the clock. The actor is never in the key. KetQL keys on the translated SQL, so two
      spellings of one query share an entry.
    * TTL (`ttl/2`): a range ending in the last hour (or later) 30 s, in the last day 5 min, else 24 h.
    * Singleflight (`fetch/3`): Cachex's courier runs one fallback per key and the concurrent callers wait on it.
      The fallback takes the concurrency slot, so waiters hold none. Errors reach every waiter and are not
      stored; a crashed fallback fails its waiters instead of hanging them.
    * Abandoned statements: every caller of `fetch/3` is registered as a waiter of its key (`Ket.Insights.Waiters`,
      gone when the caller dies). With `opts[:on_abandon]` the fallback polls the waiters every 200 ms; when none is
      left (a disconnect, a timeout, a killed request) it calls `on_abandon` (a `KILL QUERY` of its ClickHouse id)
      and stops, so nothing keeps running for nobody.
    * Memory: values are `{size, result, env_id}`; every 3 s the least recently written entries are pruned while
      the total is over 512 MB.
    * `overrides_epoch`: identity merges and unmerges broadcast `{:overrides_changed, env_id}` on `Ket.PubSub`
      topic `"insights:overrides"`. The epoch goes up 90 s later, once the `ket_canon` dictionary shows the
      change (02 §8, p99 ≤ 90 s), and at most once per 90 s per env: changes in the meantime wait for the next.
    * Invalidation across the cluster: `config_version` and the epoch are in the key, so a bump is seen by every
      node; `clear/1` broadcasts `{:clear, env_id}` on `"insights:cache"` and every node drops the env's entries.
    * Stats: telemetry `[:ket, :insights, :cache]` with `%{count: 1}` and metadata `%{result: :hit | :miss |
      :refresh, env_id}` per lookup, and per-env counters on each node (`stats/1`, `cluster_stats/1`).
    * Background refresh (02 §10.5 `RefreshDashboard`, without dashboards): an insight whose statements took over
      10 s is remembered on the node that ran it (`hot/3`, at most #{1000} entries, dropped after 24 h without a
      read; the re-run itself is not a read) and re-run with `cache: :background` every 15 minutes (every minute
      when its range ends in the last hour), so the next read is a hit. The cache is per node, so this is a per-node timer, not an Oban job.
  """
  use GenServer

  alias Ket.Error
  alias Ket.Query.Ctx

  @cache :ket_insights_results
  @epochs :ket_insights_epochs
  @stats :ket_insights_cache_stats
  @hot :ket_insights_hot
  @waiters Ket.Insights.Waiters
  @topic "insights:overrides"
  @clear_topic "insights:cache"
  @max_bytes 512 * 1024 * 1024
  @check_ms 3000
  @lag_ms 90_000
  @poll_ms 200
  @max_hot 1000
  @hot_ms 10_000
  @hot_keep_ms 86_400_000
  @refresh_ms 900_000
  @live_refresh_ms 60_000
  @hot_check_ms 30_000
  # local time is at most 12 h behind UTC, and `prep.to` reads a local date or datetime as UTC
  @local_slack 12 * 3600

  @doc false
  def child_specs,
    do: [
      Supervisor.child_spec({Cachex, [@cache, []]}, id: @cache),
      Registry.child_spec(keys: :duplicate, name: @waiters),
      __MODULE__
    ]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The PubSub topic of overrides changes."
  def topic, do: @topic

  @doc """
  The TTL in ms for a validated range (`prep` of `Ket.Query.Validate.run/2`: `range: {from, to}` specs and the
  estimated end `to`) at the query clock `now`.
  """
  @spec ttl(map, DateTime.t()) :: pos_integer
  def ttl(%{range: {_, spec}, to: to}, now) do
    to = if local?(spec), do: DateTime.add(to, @local_slack), else: to
    age = DateTime.diff(now, to)

    cond do
      age <= 3600 -> 30_000
      age <= 86_400 -> 300_000
      true -> 86_400_000
    end
  end

  defp local?({kind, _}), do: kind in [:date, :local]
  defp local?(_), do: false

  @doc "True when the range is relative to `now`, so the key carries the clock bucket."
  @spec relative?(map) :: boolean
  def relative?(%{range: {from, to}}),
    do: Enum.any?([from, to], &(&1 == :now or elem(&1, 0) == :rel))

  @doc """
  The cache key of one compiled statement of `env_id`. `opts`: `:config_version` (default 0), `:now_bucket`
  (nil for an absolute range).
  """
  @spec key(String.t(), Ket.Query.Compiled.t() | map, map | keyword) :: binary
  def key(env_id, %{sql: sql, params: params}, opts) do
    term =
      {env_id, sql, Map.delete(params, "now"), opts[:now_bucket], opts[:config_version] || 0,
       epoch(env_id)}

    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
  end

  @doc """
  The background refresh name of one compiled statement of `env_id`: like `key/3` without the clock bucket, the
  config version and the epoch, so a bump replaces the hot entry instead of adding one.
  """
  @spec hot_key(String.t(), Ket.Query.Compiled.t() | map) :: binary
  def hot_key(env_id, %{sql: sql, params: params}),
    do:
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({env_id, sql, Map.delete(params, "now")}, [:deterministic])
      )

  @doc "The env's `overrides_epoch` on this node."
  @spec epoch(String.t()) :: non_neg_integer
  def epoch(env_id) do
    case :ets.lookup(@epochs, env_id) do
      [{_, e}] -> e
      [] -> 0
    end
  end

  @doc """
  The cached result for `key`, else `fun.()` run once for every concurrent caller of the key. `fun` returns
  `{:ok, %Result{}}` (kept for `opts[:ttl]` ms) or `{:error, %Ket.Error{}}` (not kept). `opts[:refresh]` skips
  the read and stores the new result. `meta` gets `cached` and `computed_at` (`opts[:now]`, the query clock).
  `opts[:env_id]` tags the entry (stats, `clear/1`); `opts[:on_abandon]` see the moduledoc.
  """
  @spec fetch(binary, (-> {:ok, Ket.Query.Result.t()} | {:error, Error.t()}), map | keyword) ::
          {:ok, Ket.Query.Result.t()} | {:error, Error.t()}
  def fetch(key, fun, opts) do
    {:ok, _} = Registry.register(@waiters, key, nil)

    try do
      if opts[:refresh] do
        count(opts[:env_id], :refresh)

        with {:ok, r} <- compute(key, fun, opts) do
          {:ok, true} =
            Cachex.put(@cache, key, {:erlang.external_size(r), r, opts[:env_id]},
              expire: opts[:ttl]
            )

          {:ok, r}
        end
      else
        singleflight(key, fun, opts)
      end
    after
      Registry.unregister(@waiters, key)
    end
  end

  defp singleflight(key, fun, opts) do
    case Cachex.fetch(@cache, key, fn -> commit(compute(key, fun, opts), opts) end) do
      {:commit, {_, r, _}} ->
        count(opts[:env_id], :miss)
        {:ok, r}

      {:ok, {_, r, _}} ->
        count(opts[:env_id], :hit)
        {:ok, %{r | meta: %{r.meta | cached: true}}}

      {:ignore, {:error, %Error{}} = error} ->
        error

      # the fallback raised or exited: its waiters get this, nothing is stored
      {:error, _} ->
        {:error, Error.new(:internal, "query failed")}
    end
  end

  defp compute(key, fun, opts) do
    watchdog =
      if abandon = opts[:on_abandon], do: watch(key, self(), Ket.Analytics.bind(abandon))

    try do
      with {:ok, r} <- fun.(),
           do: {:ok, %{r | meta: Map.merge(r.meta, %{cached: false, computed_at: opts[:now]})}}
    after
      if watchdog, do: send(watchdog, :done)
    end
  end

  # polls the key's waiters; when the last one is gone, cancels the statement and stops the computing process
  defp watch(key, worker, abandon) do
    spawn(fn ->
      ref = Process.monitor(worker)
      watch_loop(key, worker, abandon, ref)
    end)
  end

  defp watch_loop(key, worker, abandon, ref) do
    receive do
      :done -> :ok
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @poll_ms ->
        if Registry.lookup(@waiters, key) == [] do
          abandon.()
          Process.exit(worker, :kill)
        else
          watch_loop(key, worker, abandon, ref)
        end
    end
  end

  defp commit({:ok, r}, opts),
    do: {:commit, {:erlang.external_size(r), r, opts[:env_id]}, expire: opts[:ttl]}

  defp commit(error, _), do: {:ignore, error}

  # ---- stats and clearing ----

  defp count(nil, _), do: :ok

  defp count(env_id, result) do
    :telemetry.execute([:ket, :insights, :cache], %{count: 1}, %{result: result, env_id: env_id})
    pos = %{hit: 2, miss: 3, refresh: 4}[result]

    if :ets.whereis(@stats) != :undefined,
      do: :ets.update_counter(@stats, env_id, {pos, 1}, {env_id, 0, 0, 0})

    :ok
  end

  @doc "This node's entries, bytes and lookup counters (since start) of the env."
  @spec stats(String.t()) :: map
  def stats(env_id) do
    sizes =
      :ets.select(@cache, [{{:entry, :_, {:"$1", :_, env_id}, :_, :_}, [], [:"$1"]}])

    {hits, misses, refreshes} =
      case :ets.lookup(@stats, env_id) do
        [{_, h, m, r}] -> {h, m, r}
        [] -> {0, 0, 0}
      end

    %{
      node: node(),
      entries: length(sizes),
      bytes: Enum.sum(sizes),
      hits: hits,
      misses: misses,
      refreshes: refreshes,
      hot: :ets.select_count(@hot, [{{{env_id, :_}, :_, :_, :_, :_}, [], [true]}])
    }
  end

  @doc "`stats/1` of every connected node (a node that does not answer in 2 s is left out)."
  @spec cluster_stats(String.t()) :: [map]
  def cluster_stats(env_id) do
    [node() | Node.list()]
    |> :erpc.multicall(__MODULE__, :stats, [env_id], 2000)
    |> Enum.flat_map(fn
      {:ok, s} -> [s]
      _ -> []
    end)
  end

  @doc "Drops the env's cached results and background refreshes on every node."
  @spec clear(String.t()) :: :ok
  def clear(env_id), do: Phoenix.PubSub.broadcast(Ket.PubSub, @clear_topic, {:clear, env_id})

  @doc false
  def clear_local(env_id) do
    keys = :ets.select(@cache, [{{:entry, :"$1", {:_, :_, env_id}, :_, :_}, [], [:"$1"]}])
    Enum.each(keys, &Cachex.del(@cache, &1))
    :ets.select_delete(@hot, [{{{env_id, :_}, :_, :_, :_, :_}, [], [true]}])
    length(keys)
  end

  # ---- background refresh ----

  @doc """
  Remembers (or touches) a slow insight for the background refresh. `hot_key` names it within the env, `run` is
  a 0-arity function re-running it with `cache: :background`, `ms` how long it took (only > 10 s is remembered),
  `live` true when its range ends in the last hour.
  """
  @spec hot(String.t(), term, map) :: :ok
  def hot(env_id, hot_key, %{run: run, ms: ms, live: live}) do
    # the refresh runs from the refresher process: keep the caller's analytics backend
    run = Ket.Analytics.bind(run)
    now = System.monotonic_time(:millisecond)
    k = {env_id, hot_key}

    cond do
      :ets.whereis(@hot) == :undefined ->
        :ok

      :ets.member(@hot, k) ->
        # the newest `run` carries the current config version
        :ets.update_element(@hot, k, [{2, run}, {3, live}, {4, now}])
        :ok

      ms > @hot_ms and :ets.info(@hot, :size) < @max_hot ->
        :ets.insert(@hot, {k, run, live, now, now})
        :ok

      true ->
        :ok
    end
  end

  @doc false
  # one pass: drops entries nobody read for a day, re-runs the due ones (one task each, under the usual slots)
  def refresh_hot do
    now = System.monotonic_time(:millisecond)

    :ets.select_delete(@hot, [
      {{:_, :_, :_, :"$1", :_}, [{:<, :"$1", now - @hot_keep_ms}], [true]}
    ])

    for {k, run, live, _, last} <- :ets.tab2list(@hot),
        now - last >= if(live, do: @live_refresh_ms, else: @refresh_ms) do
      :ets.update_element(@hot, k, {5, now})
      Task.start(run)
    end

    :ok
  end

  @doc false
  # prunes the least recently written entries until the sizes total at most `max` bytes
  def prune(max \\ @max_bytes) do
    # Cachex 4.1 rows are `{:entry, key, value, modified, expiration}`; select {modified, key, size}
    entries =
      :ets.select(@cache, [
        {{:entry, :"$1", {:"$2", :_, :_}, :"$3", :_}, [], [{{:"$3", :"$1", :"$2"}}]}
      ])

    total = entries |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    if total > max do
      _ =
        entries
        |> Enum.sort()
        |> Enum.reduce_while(total, fn
          _, t when t <= max ->
            {:halt, t}

          {_, key, size}, t ->
            Cachex.del(@cache, key)
            {:cont, t - size}
        end)
    end

    :ok
  end

  # ---- server: epochs, clearing, the memory check, the background refresh ----

  @impl true
  def init(_) do
    :ets.new(@epochs, [:named_table, :protected, read_concurrency: true])
    :ets.new(@stats, [:named_table, :public, write_concurrency: true])
    :ets.new(@hot, [:named_table, :public, write_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @clear_topic)
    Process.send_after(self(), :check, @check_ms)
    Process.send_after(self(), :refresh_hot, @hot_check_ms)
    # env_id => :pending (a bump is scheduled) | :again (another change came in since)
    {:ok, %{}}
  end

  @impl true
  def handle_info({:overrides_changed, env}, pending) do
    case Ctx.new(env_id: env) do
      {:ok, %{env_id: id}} ->
        case pending do
          %{^id => _} ->
            {:noreply, Map.put(pending, id, :again)}

          _ ->
            Process.send_after(self(), {:bump, id}, @lag_ms)
            {:noreply, Map.put(pending, id, :pending)}
        end

      {:error, _} ->
        {:noreply, pending}
    end
  end

  def handle_info({:bump, id}, pending) do
    :ets.update_counter(@epochs, id, 1, {id, 0})

    if pending[id] == :again do
      Process.send_after(self(), {:bump, id}, @lag_ms)
      {:noreply, Map.put(pending, id, :pending)}
    else
      {:noreply, Map.delete(pending, id)}
    end
  end

  def handle_info({:clear, env_id}, pending) do
    clear_local(env_id)
    {:noreply, pending}
  end

  def handle_info(:check, pending) do
    prune()
    Process.send_after(self(), :check, @check_ms)
    {:noreply, pending}
  end

  def handle_info(:refresh_hot, pending) do
    refresh_hot()
    Process.send_after(self(), :refresh_hot, @hot_check_ms)
    {:noreply, pending}
  end
end
