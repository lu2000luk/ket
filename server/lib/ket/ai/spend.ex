defmodule Ket.AI.Spend do
  @moduledoc """
  Live spend counters (04 §10.1, R-12): `{requests, tokens, cost_micros}` per scope (`env`, `key` (`key_`), `user`
  (`usr_`), `alias` (`mdl_`), `app` (the app name of 04 §25.4)) and window, for every `Ket.AI.Window` unit (minute to year, calendar-aligned in the
  project timezone, 01 §4.9). A counter is keyed `(env, scope, id, unit, window_start)`: a new window starts at
  zero, no reset job; the previous window stays readable until the one after it ends.

  ETS `:ket_ai_spend` holds per key three columns, the value being their sum:

    * `local`: requests this node finished since it started, `update_counter` in the request process (`add/5`);
    * `remote`: the other nodes' deltas, broadcast every `tick_ms` (1 s) on PubSub `ai_spend` (non-zero deltas
      only); lost broadcasts are repaired by the anti-entropy pass every `anti_entropy_ms` (5 min), which raises
      `remote` to `ClickHouse total − base − local` when that is larger;
    * `base`: what ClickHouse holds for the part of a window before this node started (`[start, boot)`), loaded
      once per env, lazily (the first `add/5` or `current/4` of the env starts it; `wait: true` reads wait for
      it). Sums come from `ai_spend_15m` (exact for any timezone: offsets are multiples of 15 minutes) and the raw
      `ai_requests` rows of the last partial quarter hour and of minute windows.

  So the counters are exact on one node; across nodes the error is bounded by one tick of cluster spend plus lost
  broadcasts until the next anti-entropy pass (04 §10.1).
  shortcut: user counters use the same broadcast as env/key/alias instead of the `Ket.Shard` owner + Cachex mirror
  of §10.1; a cluster with very many concurrently active users pays one delta per user and window per tick. Move
  them to the shard owner when that shows up. Conversation counters live in conversation state (#78).

  Options (`config :ket, Ket.AI.Spend` or the child spec): `conn` (ClickHouse, default `:read`), `tick_ms`,
  `anti_entropy_ms`, `boot` (unix seconds this node's counting started, tests).
  """
  use GenServer
  require Logger

  alias Ket.AI.{Snapshot, Window}

  @table :ket_ai_spend
  @meta :ket_ai_spend_meta
  @topic "ai_spend"
  @zero "00000000-0000-0000-0000-000000000000"
  @prefix %{"key" => {:key, "key"}, "user" => {:user, "usr"}, "alias" => {:alias, "mdl"}}
  @scopes [:key, :user, :alias, :app]
  @retry_ms 10_000

  @type scope :: :env | :key | :user | :alias | :app
  @type value :: %{
          requests: non_neg_integer(),
          tokens: non_neg_integer(),
          cost_micros: non_neg_integer()
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Counts one finished request of `env_id` at `ts_ms` (unix ms, the request's receipt) in every window of the env
  scope and of each id in `ids` (`%{key:, user:, alias:, app:}`, nil skipped).
  """
  @spec add(String.t(), map(), integer(), non_neg_integer(), non_neg_integer()) :: :ok
  def add(env_id, ids, ts_ms, tokens, cost),
    do: bump(env_id, ids, ts_ms, [{2, 1}, {3, tokens}, {4, cost}])

  @doc """
  Reserves `cost` micro-USD of an unfinished request at `ts_ms` in the same windows as `add/5` (no request, no
  tokens), so in-flight spend shows in the counters; `release/4` with the same arguments takes it back. Realtime
  sessions reserve per minute and release at close, when `add/5` counts the real usage (04 §25.7).
  """
  @spec reserve(String.t(), map(), integer(), non_neg_integer()) :: :ok
  def reserve(env_id, ids, ts_ms, cost), do: bump(env_id, ids, ts_ms, [{4, cost}])

  @doc "Takes back a `reserve/4` (same arguments)."
  @spec release(String.t(), map(), integer(), non_neg_integer()) :: :ok
  def release(env_id, ids, ts_ms, cost), do: bump(env_id, ids, ts_ms, [{4, -cost}])

  defp bump(env_id, ids, ts_ms, ops) do
    starts = starts(env_id, div(ts_ms, 1000))

    for {scope, id} <- scope_ids(ids), {unit, start} <- starts do
      k = {env_id, scope, id, unit, start}
      :ets.update_counter(@table, k, ops, empty(k))
    end

    ensure_loaded(env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @max_apps 200

  @doc """
  The app name to count `app` under in `env_id`: itself while the env has seen fewer than #{@max_apps} distinct apps
  on this node, else `"other"` (the app header is client-controlled; this bounds counters and rollup rows).
  shortcut: node-local and reset on restart, so the cluster-wide distinct count can exceed the cap; register apps
  when a fixed list is wanted.
  """
  @spec app(String.t(), String.t() | nil) :: String.t() | nil
  def app(_env_id, nil), do: nil

  def app(env_id, app) do
    cond do
      :ets.member(@meta, {:app, env_id, app}) -> app
      :ets.update_counter(@meta, {:apps, env_id}, 1, {{:apps, env_id}, 0}) > @max_apps -> "other"
      true -> :ets.insert(@meta, {{:app, env_id, app}}) && app
    end
  rescue
    ArgumentError -> app
  end

  defp scope_ids(ids),
    do: [{:env, ""} | for(s <- @scopes, id = ids[s], is_binary(id), do: {s, id})]

  @doc """
  The counters of one scope (`:env` with id nil) in every unit's window holding `at` (unix seconds, default now):
  `%{minute: value, hour: …, year: …}`. Opts: `at`, `wait: true` (wait up to 15 s for the env's ClickHouse base).
  """
  @spec current(String.t(), scope(), String.t() | nil, keyword()) :: %{Window.unit() => value()}
  def current(env_id, scope, id, opts \\ []) do
    if opts[:wait], do: await(env_id), else: try_load(env_id)
    at = opts[:at] || System.os_time(:second)
    id = if scope == :env, do: "", else: id

    for {unit, start} <- starts(env_id, at), into: %{} do
      {unit, value({env_id, scope, id, unit, start})}
    end
  end

  @doc """
  The script view (04 §10.1, OD-04): `ctx.spending` (`user_id` nil, the env) or `ctx.user.spending`, six windows of
  `{requests, tokens, costMicros}` with string keys. Never waits for the ClickHouse base.
  """
  @spec ctx_view(String.t(), String.t() | nil) :: map()
  def ctx_view(env_id, user_id \\ nil) do
    {scope, id} = if user_id, do: {:user, user_id}, else: {:env, nil}

    for {unit, v} <- current(env_id, scope, id), into: %{} do
      {Atom.to_string(unit),
       %{"requests" => v.requests, "tokens" => v.tokens, "costMicros" => v.cost_micros}}
    end
  end

  @doc """
  `{window_start, value}` of one scope's current `unit` window (the budget check, #82; never waits). `tz`: the
  project timezone when the caller has it (else read from the snapshot).
  """
  @spec window(String.t(), scope(), String.t(), Window.unit(), String.t() | nil) ::
          {integer(), value()}
  def window(env_id, scope, id, unit, tz \\ nil) do
    try_load(env_id)
    {_, start} = List.keyfind(starts(env_id, System.os_time(:second), tz), unit, 0)
    {start, value({env_id, scope, if(scope == :env, do: "", else: id), unit, start})}
  end

  @doc "The counter of one window (`start` from `Ket.AI.Window.start/3`)."
  @spec value({String.t(), scope(), String.t(), Window.unit(), integer()}) :: value()
  def value(k) do
    case lookup(k) do
      [{_, lr, lt, lc, rr, rt, rc, br, bt, bc}] ->
        %{requests: lr + rr + br, tokens: lt + rt + bt, cost_micros: lc + rc + bc}

      [] ->
        %{requests: 0, tokens: 0, cost_micros: 0}
    end
  end

  defp lookup(k) do
    :ets.lookup(@table, k)
  rescue
    ArgumentError -> []
  end

  @doc "The env's project timezone (from the AI snapshot)."
  @spec tz(String.t()) :: String.t()
  def tz(env_id), do: Snapshot.get(env_id).env.tz

  # window starts are constant within a minute (every timezone offset is whole minutes)
  defp starts(env_id, s, tz \\ nil) do
    minute = s - Integer.mod(s, 60)
    tz = tz || tz(env_id)

    case meta({:win, env_id}) do
      [{_, ^minute, ^tz, starts}] ->
        starts

      _ ->
        starts = Window.starts(s, tz)

        try do
          :ets.insert(@meta, {{:win, env_id}, minute, tz, starts})
        rescue
          ArgumentError -> :ok
        end

        starts
    end
  end

  defp meta(k) do
    :ets.lookup(@meta, k)
  rescue
    ArgumentError -> []
  end

  defp empty(k), do: {k, 0, 0, 0, 0, 0, 0, 0, 0, 0}

  defp try_load(env_id) do
    ensure_loaded(env_id)
  rescue
    ArgumentError -> :ok
  end

  defp ensure_loaded(env_id) do
    if not :ets.member(@meta, {:loaded, env_id}) and :ets.insert_new(@meta, {{:loading, env_id}}),
      do: GenServer.cast(__MODULE__, {:load, env_id})
  end

  defp await(env_id) do
    if meta({:loaded, env_id}) == [] and Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:await, env_id}, 15_000)

    :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Sends the pending deltas, prunes and (with `anti_entropy: true`) repairs now. For tests."
  @spec tick(keyword()) :: :ok
  def tick(opts \\ []), do: GenServer.call(__MODULE__, {:tick, opts}, 30_000)

  @doc "Drops every counter and load mark; `boot` sets when counting started, `now` pins the clock of loads and prunes. For tests."
  @spec reset(keyword()) :: :ok
  def reset(opts \\ []), do: GenServer.call(__MODULE__, {:reset, opts})

  # --- server ---------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    for t <- [@table, @meta],
        :ets.whereis(t) == :undefined,
        do:
          :ets.new(t, [
            :named_table,
            :public,
            :set,
            write_concurrency: true,
            read_concurrency: true
          ])

    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, tasks} = Task.Supervisor.start_link()

    st = %{
      opts: opts,
      boot: opt(opts, :boot) || System.os_time(:second),
      now: nil,
      sent: %{},
      loads: %{},
      tasks: tasks
    }

    Process.send_after(self(), :tick, opt(opts, :tick_ms))
    Process.send_after(self(), :anti_entropy, opt(opts, :anti_entropy_ms))
    {:ok, st}
  end

  @impl true
  def handle_cast({:load, env_id}, st), do: {:noreply, start_load(st, env_id, nil)}

  @impl true
  def handle_call({:await, env_id}, from, st) do
    if meta({:loaded, env_id}) != [],
      do: {:reply, :ok, st},
      else: {:noreply, start_load(st, env_id, from)}
  end

  def handle_call({:tick, opts}, _from, st) do
    st = st |> broadcast() |> prune()
    if opts[:anti_entropy], do: Enum.each(loaded_envs(), &load(&1, :repair, st))
    {:reply, :ok, st}
  end

  def handle_call({:reset, opts}, _from, st) do
    # a load still running computed its base for the old boot: stop it before the counters go
    for {ref, {_, waiters, pid}} <- st.loads do
      Process.demonitor(ref, [:flush])
      Task.Supervisor.terminate_child(st.tasks, pid)
      Enum.each(waiters, &GenServer.reply(&1, :ok))
    end

    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@meta)

    {:reply, :ok,
     %{
       st
       | sent: %{},
         loads: %{},
         boot: opts[:boot] || System.os_time(:second),
         now: opts[:now]
     }}
  end

  @impl true
  def handle_info(:tick, st) do
    Process.send_after(self(), :tick, opt(st.opts, :tick_ms))
    {:noreply, st |> broadcast() |> prune()}
  end

  def handle_info(:anti_entropy, st) do
    Process.send_after(self(), :anti_entropy, opt(st.opts, :anti_entropy_ms))
    envs = loaded_envs()
    Task.Supervisor.start_child(st.tasks, fn -> Enum.each(envs, &load(&1, :repair, st)) end)
    {:noreply, st}
  end

  def handle_info({:ai_spend, from, deltas}, st) when from != node() do
    for {k, r, t, c} <- deltas,
        do: :ets.update_counter(@table, k, [{5, r}, {6, t}, {7, c}], empty(k))

    {:noreply, st}
  end

  def handle_info({ref, result}, %{loads: loads} = st) when is_map_key(loads, ref) do
    Process.demonitor(ref, [:flush])
    {env_id, waiters, _} = loads[ref]
    done(env_id, result)
    Enum.each(waiters, &GenServer.reply(&1, :ok))
    {:noreply, %{st | loads: Map.delete(loads, ref)}}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{loads: loads} = st) when is_map_key(loads, ref) do
    {env_id, waiters, _} = loads[ref]
    done(env_id, :error)
    Enum.each(waiters, &GenServer.reply(&1, :ok))
    {:noreply, %{st | loads: Map.delete(loads, ref)}}
  end

  def handle_info({:unblock, env_id}, st) do
    :ets.delete(@meta, {:loading, env_id})
    {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp opt(opts, k) do
    defaults = [tick_ms: 1_000, anti_entropy_ms: 300_000]
    Keyword.get(opts, k) || Keyword.get(Application.get_env(:ket, __MODULE__, []), k, defaults[k])
  end

  defp start_load(st, env_id, from) do
    case Enum.find(st.loads, fn {_, {e, _, _}} -> e == env_id end) do
      {ref, {e, waiters, pid}} ->
        %{
          st
          | loads: Map.put(st.loads, ref, {e, if(from, do: [from | waiters], else: waiters), pid})
        }

      nil ->
        :ets.insert(@meta, {{:loading, env_id}})
        task = Task.Supervisor.async_nolink(st.tasks, fn -> load(env_id, :base, st) end)

        %{
          st
          | loads: Map.put(st.loads, task.ref, {env_id, if(from, do: [from], else: []), task.pid})
        }
    end
  end

  defp done(env_id, :ok) do
    :ets.insert(@meta, {{:loaded, env_id}})
    :ets.delete(@meta, {:loading, env_id})
  end

  # ClickHouse unavailable: counting goes on from zero base; the next request retries after a pause
  defp done(env_id, _error), do: Process.send_after(self(), {:unblock, env_id}, @retry_ms)

  defp loaded_envs, do: for({{:loaded, e}} <- :ets.match_object(@meta, {{:loaded, :_}}), do: e)

  # --- broadcast and prune ----------------------------------------------------------------------------------------

  defp broadcast(st) do
    rows =
      :ets.select(@table, [
        {{:"$1", :"$2", :"$3", :"$4", :_, :_, :_, :_, :_, :_}, [],
         [{{:"$1", :"$2", :"$3", :"$4"}}]}
      ])

    {deltas, sent} =
      Enum.reduce(rows, {[], st.sent}, fn {k, r, t, c} = row, {acc, sent} ->
        {sr, stk, sc} = Map.get(sent, k, {0, 0, 0})

        if {r, t, c} == {sr, stk, sc},
          do: {acc, sent},
          else: {[{k, r - sr, t - stk, c - sc} | acc], Map.put(sent, k, Tuple.delete_at(row, 0))}
      end)

    if deltas != [],
      do: Phoenix.PubSub.broadcast_from(Ket.PubSub, self(), @topic, {:ai_spend, node(), deltas})

    %{st | sent: sent}
  end

  # a window is dropped once the window after it has ended too
  defp prune(st) do
    now = now(st)
    keys = :ets.select(@table, [{{:"$1", :_, :_, :_, :_, :_, :_, :_, :_, :_}, [], [:"$1"]}])
    tzs = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Map.new(&{&1, prune_tz(&1)})

    old =
      for {env_id, _, _, unit, start} = k <- keys,
          tz = tzs[env_id],
          tz != nil,
          Window.next(unit, Window.next(unit, start, tz), tz) <= now,
          do: k

    Enum.each(old, &:ets.delete(@table, &1))
    %{st | sent: Map.drop(st.sent, old)}
  end

  defp now(st), do: st.now || System.os_time(:second)

  # the env's own timezone even before this node cached its window starts (a base load or remote deltas fill
  # counters first); nil skips the env for this pass when the AI snapshot cannot be read
  defp prune_tz(env_id) do
    case meta({:win, env_id}) do
      [{_, _, tz, _}] -> tz
      [] -> tz(env_id)
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # --- ClickHouse base and repair ---------------------------------------------------------------------------------

  # :base — the part of each current/previous window before boot; :repair — the whole window up to now, raising
  # `remote` where ClickHouse shows more than this node knows of
  defp load(env_id, mode, st) do
    now = now(st)
    tz = tz(env_id)
    until = if mode == :base, do: st.boot, else: now

    Enum.reduce_while(Window.units(), :ok, fn unit, :ok ->
      cur = Window.start(unit, now, tz)
      prev = Window.prev(unit, cur, tz)

      with true <- prev < until,
           {:ok, rows} <- sums(st, env_id, unit, prev, cur, until) do
        Enum.each(rows, &apply_row(&1, env_id, unit, prev, cur, mode))
        {:cont, :ok}
      else
        false -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp apply_row([w, scope, uuid, r, t, c], env_id, unit, prev, cur, mode) do
    with {:ok, scope, id} <- scope_id(scope, uuid) do
      k = {env_id, scope, id, unit, if(w == 1, do: cur, else: prev)}
      :ets.insert_new(@table, empty(k))

      case mode do
        :base ->
          :ets.update_element(@table, k, [{8, r}, {9, t}, {10, c}])

        :repair ->
          [{_, lr, lt, lc, rr, rt, rc, br, bt, bc}] = :ets.lookup(@table, k)

          :ets.update_element(@table, k, [
            {5, max(rr, r - br - lr)},
            {6, max(rt, t - bt - lt)},
            {7, max(rc, c - bc - lc)}
          ])
      end
    end
  end

  defp scope_id("env", _), do: {:ok, :env, ""}

  defp scope_id("app", ""), do: :error
  defp scope_id("app", app), do: {:ok, :app, app}

  defp scope_id(scope, uuid) when is_map_key(@prefix, scope) do
    {atom, prefix} = @prefix[scope]

    case Ecto.UUID.dump(uuid) do
      {:ok, bin} -> {:ok, atom, Ket.ID.encode(prefix, bin)}
      :error -> :error
    end
  end

  defp scope_id(_, _), do: :error

  defp sums(st, env_id, unit, from, cur, until) do
    # minute windows (and the tail after the last whole quarter hour) come from the raw rows
    cut = if unit == :minute, do: from, else: max(from, until - Integer.mod(until, 900))

    sql = """
    SELECT w, s.1, s.2, sum(r), sum(t), sum(c) FROM (
      SELECT if(bucket >= toDateTime({cur:Int64}, 'UTC'), 1, 0) AS w, key_id, user_id, alias_id,
        CAST(app, 'String') AS app,
        toUInt64(requests) AS r, toUInt64(tokens) AS t, toUInt64(cost_micros) AS c
      FROM ai_spend_15m
      WHERE env_id = {env:UUID} AND bucket >= toDateTime({from:Int64}, 'UTC') AND bucket < toDateTime({cut:Int64}, 'UTC')
      UNION ALL
      SELECT if(ts >= fromUnixTimestamp64Milli({cur_ms:Int64}, 'UTC'), 1, 0) AS w, key_id, user_id, alias_id,
        CAST(app, 'String') AS app, toUInt64(1) AS r,
        if(insured = 1, 0, toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens) AS t,
        toUInt64(greatest(cost_micros, 0)) AS c
      FROM ai_requests FINAL
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({cut_ms:Int64}, 'UTC')
        AND ts < fromUnixTimestamp64Milli({until_ms:Int64}, 'UTC')
    )
    ARRAY JOIN [('env', ''), ('key', toString(key_id)), ('user', toString(user_id)),
      ('alias', toString(alias_id)), ('app', app)] AS s
    WHERE s.1 = 'env' OR (s.2 != '#{@zero}' AND s.2 != '')
    GROUP BY w, s.1, s.2
    """

    params = %{
      "env" => uuid(env_id),
      "cur" => cur,
      "from" => from,
      "cut" => cut,
      "cur_ms" => cur * 1000,
      "cut_ms" => cut * 1000,
      "until_ms" => until * 1000
    }

    case Ket.Analytics.query({sql, params}, conn: opt(st.opts, :conn) || :read) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, e} ->
        # a backend may return a bare reason (DuckDB's :analytics_not_running), not an exception
        why = if is_exception(e), do: Exception.message(e), else: inspect(e)
        Logger.warning("AI spend base of #{env_id} not loaded: #{why}")
        {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp uuid(id) do
    {:ok, bin} = Ket.ID.decode(id, "env")
    Ecto.UUID.cast!(bin)
  end
end
