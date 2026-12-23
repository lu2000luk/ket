defmodule Ket.Insights do
  @moduledoc """
  Insights (02 §10): runs an insight AST through `Ket.Query` and shapes the rows into the response the
  dashboard, REST, MCP and the agent share. Stage 1 serves `trends`; funnels and retention plug in at
  `shape/3` (one clause per kind) and in `Ket.Query.compile_prepared/3`.

  Response (string-keyed maps are the JSON; here atom keys):

      %{kind: "trends", interval: "day", timezone: "Europe/Rome",
        series: [%{series: 0, label: "...", event: "...", math: "total", breakdown: nil | "value",
                   total: 12 | nil, data: [%{bucket: "2026-03-01T00:00:00+01:00", ts: 1772319600, value: 3}]}],
        formula: nil | [%{label: "A / B", breakdown: nil | "value", data: [...]}],
        compare: nil | [series, ...],          # the previous period, same shape; overlay by index
        meta: %{query_ms, rows_read, bytes_read, plans: [:rollup | :raw], rollup: "event_hourly" | nil,
                sampled: nil | 0.1, cached: false, computed_at: DateTime | absent}}

  `total` is the sum of the buckets for `total` and `sum` (additive) and nil for the rest, because summing
  per-bucket uniques or averages is wrong. Counting maths fill empty buckets with 0, property aggregates with nil
  (`Ch` decodes ClickHouse inf/nan as nil); a `total` that overflows Float64 is nil.

  With a breakdown, each series picks its own top values, so a formula pairs series by breakdown value and is
  nil where a value is in only some of them; `compare` carries series only (no formula), and the previous
  period picks its own top values too.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Query,
      Ket.Error,
      Ket.Exports,
      Ket.ID,
      Ket.Repo,
      Ket.Types.Icon,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Async,
      Cache,
      Dashboards,
      Dashboards.Action,
      Narrative,
      ObsTiles,
      ReportRun,
      Reports,
      Saved,
      Shares,
      SQL,
      SQL.History,
      Templates,
      TimeHeatmap,
      TileCache,
      Views,
      Widgets
    ]

  alias Ket.Error

  alias Ket.Insights.{
    Aggregates,
    Async,
    Cache,
    Correlation,
    Funnels,
    Incremental,
    Lifecycle,
    Paths,
    Retention,
    Stickiness,
    TimeHeatmap,
    Trends
  }

  alias Ket.Query
  alias Ket.Query.{Formula, Params, Range, Result, Validate}

  @counting ~w(total dau wau mau unique_users unique_sessions first_time)
  @additive ~w(total sum)

  @doc """
  Runs an insight. `opts`: the `Ket.Query.Ctx` fields (`:env_id` is required) plus `:conn` (default
  `:read`), `:cache` (`true`, `:refresh` to skip the read and store the new result, default `false`;
  `Ket.Insights.Cache`), `:config_version` (the env's, part of the cache key) and `:executor` (default
  `Ket.Query.execute/2`; tests stub ClickHouse with it).

  With the cache on, trends ranges relative to now refresh incrementally (`Ket.Insights.Incremental`), an
  abandoned statement is killed in ClickHouse, and an insight slower than 10 s is refreshed in the background
  (`Ket.Insights.Cache`).

  `:aggregate` (`Ket.Integrations.Imports.query_opts/2`) says that the query's source has no events: the answer then
  comes from its imported numbers (`Ket.Insights.Aggregates`).
  """
  @spec run(map | Ket.Query.Ast.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def run(ast, opts) do
    case {source(ast), Keyword.pop(opts, :aggregate)} do
      {"peer:" <> _, _} -> {:error, peer_source()}
      {_, {nil, opts}} -> run_events(ast, opts)
      {_, {src, opts}} -> run_aggregate(ast, src, opts)
    end
  end

  defp source(ast) when is_struct(ast), do: Map.get(ast, :source)
  defp source(ast), do: ast[:source] || ast["source"]

  # `insights.query` and saved insights ask the peer; what runs without them must not count zero events instead
  defp peer_source,
    do:
      Error.new(
        :invalid_input,
        "this query's source is another Ket instance, which only insights.query and saved insights can ask: choose a local source here",
        %{reason: "peer_source"}
      )

  defp run_aggregate(ast, src, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])

    with {:ok, ast, prep, ctx} <- ast |> sourceless() |> Query.prepare(no_primary(ctx_opts)),
         {:ok, pairs} <- Aggregates.trends(ast, prep, ctx, src, exec) do
      {:ok,
       ast
       |> shape(prep, pairs)
       |> Trends.display(ast)
       |> cache_meta(Enum.map(pairs, &elem(&1, 1)))
       |> Map.update!(:meta, &Map.merge(&1, Aggregates.meta(src)))}
    end
  end

  # the source is chosen already: no event filter for it
  defp sourceless(q) when is_struct(q), do: %{q | source: nil}
  defp sourceless(q), do: Map.drop(q, [:source, "source"])
  defp no_primary(opts), do: Keyword.drop(opts, [:primary_source, :auto_sample])

  defp run_events(ast, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, :read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, ast, prep, ctx} <- Query.prepare(ast, ctx_opts),
         {:ok, ctx} <- rollup_tz(ctx, prep, conn),
         {:ok, ast, auto?} <- auto_sample(ast, prep, ctx, &executor.(&1, conn: conn)),
         # the plan depends on ctx.rollup_tz_ok, so re-plan with it
         {:ok, compiled} <- Query.compile_prepared(ast, prep, ctx) do
      cache = cache_opts(exec, prep, ctx, conn)
      execute = &executor.(&1, conn: conn, query_id: &2)
      inc = incremental(ast, prep, ctx, compiled, cache, execute, conn, ctx_opts)
      t0 = System.monotonic_time(:millisecond)

      compiled
      |> execute_all(ctx, execute, cache, inc)
      |> finish(%{
        ast: ast,
        opts: opts,
        ctx: ctx,
        prep: prep,
        compiled: compiled,
        cache: cache,
        t0: t0,
        auto?: auto?
      })
    end
  end

  # 02 §10.4: one cheap `event_hourly` estimate decides whether the query reads SAMPLE 0.1
  # shortcut: the estimate runs before the cache lookup, so a cached hit with auto sampling on still does one
  # small rollup read; memoize the decision per (env, range) if that shows up in Q8.
  defp auto_sample(ast, prep, ctx, execute) do
    with true <- Query.Sampling.eligible?(ast, prep, ctx),
         {:ok, %Result{rows: rows}} <-
           with_slot(ctx, fn -> execute.(Query.Sampling.estimate(ast, prep, ctx)) end) do
      {ast, auto?} = Query.Sampling.decide(ast, rows, ctx)
      {:ok, ast, auto?}
    else
      false -> {:ok, ast, false}
      {:error, _} = error -> error
    end
  end

  defp finish({:ok, results}, st) do
    %{ast: ast, opts: opts, ctx: ctx, prep: prep, compiled: compiled, cache: cache} = st
    # the background re-run is not a read: it must not keep its own entry alive
    if cache && opts[:cache] != :background,
      do: hot(ast, opts, ctx, prep, compiled, results, st.t0)

    {:ok,
     ast
     |> shape(prep, Enum.zip(compiled, results))
     |> Trends.display(ast)
     |> cache_meta(results)
     |> Map.update!(:meta, &Map.put(&1, :auto_sampled, st.auto?))}
  end

  defp finish(error, _st), do: error

  @doc """
  `run/2`, or with `wait_ms` set, the 02 §10.5 long-query path: `{:running, query_id}` when not done by then
  (`Ket.Insights.Async`). The handle becomes the request id, so the ClickHouse query ids start with it.
  """
  @spec run_async(map, keyword, non_neg_integer) ::
          {:ok, map} | {:error, Error.t()} | {:running, String.t()}
  def run_async(ast, opts, wait_ms) do
    conn = Keyword.get(opts, :conn, :read)

    with {:ok, ctx} <- Query.Ctx.new(env_id: opts[:env_id]) do
      Async.start(ctx.env_id, :insights, &run(ast, Keyword.put(opts, :request_id, &1)), wait_ms,
        progress: &Async.ch_progress(conn, &1),
        kill: &Async.ch_kill(conn, &1)
      )
    end
  end

  # trends over a range relative to now: the current statement goes through the kept buckets
  defp incremental(ast, prep, ctx, [cur | _], cache, execute, conn, ctx_opts) do
    if cache && Incremental.eligible?(ast, prep) do
      key = Cache.key(ctx.env_id, cur, %{cache | now_bucket: nil})

      tail = &tail(&1, ast, prep, ctx, execute, conn, ctx_opts)
      %{key: key, tail: tail, unit: prep.interval}
    end
  end

  defp incremental(_, _, _, _, _, _, _, _), do: nil

  # the same insight from the bucket `boundary` on, and the first bucket of the full range
  defp tail(boundary, ast, prep, ctx, execute, conn, ctx_opts) do
    tail_ast =
      put_in(ast.date_range.from, boundary |> DateTime.from_unix!() |> DateTime.to_iso8601())

    with {:ok, front} <- front(prep, ctx, conn),
         {:ok, tast, tprep, tctx} <-
           Query.prepare(tail_ast, Keyword.put(ctx_opts, :now, ctx.now)),
         {:ok, [tc | _]} <-
           Query.compile_prepared(tast, tprep, %{tctx | rollup_tz_ok: ctx.rollup_tz_ok}),
         {:ok, r} <- with_slot(ctx, fn -> execute.(tc, query_id(ctx, tc)) end) do
      {:ok, {r, front}}
    end
  end

  # the first bucket of the full range at the query clock (no table read); `:full` when the range starts inside
  # it: that partial bucket's kept value covered an earlier start
  defp front(prep, ctx, conn) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, :current, params)

    case Ket.Analytics.query(
           {"WITH #{with_sql} SELECT toUnixTimestamp(from_fill), toUnixTimestamp(from_ts)",
            params.map},
           conn: conn,
           settings: [readonly: 2]
         ) do
      {:ok, %{rows: [[ts, ts]]}} -> {:ok, ts}
      {:ok, %{rows: [[_, _]]}} -> :full
      other -> {:error, Error.ch_unavailable(__MODULE__, other)}
    end
  end

  # slow insights are refreshed in the background on this node (`Cache.hot/3`)
  defp hot(ast, opts, ctx, prep, [c | _], results, t0) do
    ms =
      if Enum.all?(results, & &1.meta[:cached]),
        do: 0,
        else: System.monotonic_time(:millisecond) - t0

    Cache.hot(ctx.env_id, Cache.hot_key(ctx.env_id, c), %{
      run: fn -> run(ast, Keyword.put(opts, :cache, :background)) end,
      ms: ms,
      live: Cache.ttl(prep, ctx.now) == 30_000
    })
  end

  @doc """
  Runs the web analytics tiles (`Ket.Query.Web`, shaped by `Ket.Insights.Web`). Same options as `run/2`.
  """
  @spec web(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def web(query, opts) do
    case Keyword.pop(opts, :aggregate) do
      {nil, opts} -> web_events(query, opts)
      {src, opts} -> web_aggregate(query, src, opts)
    end
  end

  defp web_aggregate(query, src, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    ctx_opts = ctx_opts |> no_primary() |> Keyword.put_new(:op, "insights.web")

    with {:ok, q, prep, ctx} <- query |> sourceless() |> Query.Web.prepare(ctx_opts),
         prep = Map.put(prep, :now, ctx.now),
         {:ok, pairs, unavailable} <- Aggregates.web(q, prep, ctx, src, exec) do
      {:ok,
       q
       |> Ket.Insights.Web.shape(prep, pairs)
       |> Ket.Insights.Web.without(unavailable)
       |> cache_meta(Enum.map(pairs, &elem(&1, 1)))
       |> Map.update!(:meta, &Map.merge(&1, Aggregates.meta(src, unavailable)))}
    end
  end

  defp web_events(query, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, :read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, q, prep, ctx} <-
           Query.Web.prepare(query, Keyword.put_new(ctx_opts, :op, "insights.web")),
         {:ok, ctx} <- rollup_tz(ctx, prep, conn),
         compiled = Query.Web.compile(q, prep, ctx),
         {:ok, results} <-
           execute_all(
             compiled,
             ctx,
             &executor.(&1, conn: conn, query_id: &2),
             cache_opts(exec, prep, ctx, conn),
             nil
           ) do
      {:ok, q |> Ket.Insights.Web.shape(prep, Enum.zip(compiled, results)) |> cache_meta(results)}
    end
  end

  @doc """
  Realtime web visitors (`Ket.Query.Web.compile_live/2`, shaped by `Ket.Insights.Web.shape_live/2`); never
  cached. Options as `run/2` (`:cache` is ignored).
  """
  @spec web_live(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def web_live(query, opts) do
    case Keyword.pop(opts, :aggregate) do
      {nil, opts} -> web_live_events(query, opts)
      {src, _opts} -> Aggregates.unsupported("the current visitors view", src)
    end
  end

  defp web_live_events(query, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, :read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, compiled, ctx} <- Query.Web.compile_live(query, ctx_opts),
         {:ok, results} <-
           execute_all(compiled, ctx, &executor.(&1, conn: conn, query_id: &2), nil, nil) do
      minutes = Map.get(query, :minutes) || Map.get(query, "minutes") || 5
      {:ok, Ket.Insights.Web.shape_live(minutes, Enum.zip(compiled, results))}
    end
  end

  @doc """
  Attribution, campaign and landing-page reports (05 §13.2-§13.3, `Ket.Query.Attribution`, shaped by
  `Ket.Insights.Attribution`): `kind` is `:attribution`, `:campaigns` or `:landing_pages`. Options as `web/2` plus
  `:models` and `:group_by` (attribution) and `:model` (campaigns).
  """
  @spec attribution(:attribution | :campaigns | :landing_pages, map, keyword) ::
          {:ok, map} | {:error, Error.t()}
  def attribution(kind, query, opts) do
    {shape, opts} = Keyword.split(opts, [:models, :group_by, :model])
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, :read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)
    ctx_opts = Keyword.put_new(ctx_opts, :op, "#{kind}.report")

    with {:ok, q, prep, ctx} <- Query.Attribution.prepare(query, ctx_opts),
         compiled = Query.Attribution.compile(kind, q, prep, ctx),
         {:ok, results} <-
           execute_all(
             compiled,
             ctx,
             &executor.(&1, conn: conn, query_id: &2),
             cache_opts(exec, prep, ctx, conn),
             nil
           ) do
      {:ok,
       kind
       |> Ket.Insights.Attribution.shape(q, prep, shape, Enum.zip(compiled, results))
       |> cache_meta(results)}
    end
  end

  @doc """
  Release adoption (02 §3.3, `Ket.Query.Web.compile_releases/2`, shaped by
  `Ket.Insights.Web.shape_releases/2`). Same options as `run/2`.
  """
  @spec release_adoption(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def release_adoption(query, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, :read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, compiled, prep, ctx} <- Query.Web.compile_releases(query, ctx_opts),
         {:ok, results} <-
           execute_all(
             compiled,
             ctx,
             &executor.(&1, conn: conn, query_id: &2),
             cache_opts(exec, prep, ctx, conn),
             nil
           ) do
      {:ok,
       prep
       |> Ket.Insights.Web.shape_releases(Enum.zip(compiled, results))
       |> cache_meta(results)}
    end
  end

  @doc """
  Runs statements another context compiled with the `Ket.Query` helpers (`Ket.Revenue.Query`) under the same
  concurrency slots, result cache and singleflight as `run/2`: `prep` needs `range` and `to` (`Validate.range/4`),
  `opts` are `run/2`'s `:conn`, `:cache`, `:config_version`, `:executor`. Results in statement order.
  """
  @spec run_compiled([Ket.Query.Compiled.t()], map, Ket.Query.Ctx.t(), keyword) ::
          {:ok, [Result.t()]} | {:error, Error.t()}
  def run_compiled(compiled, prep, ctx, opts) do
    conn = Keyword.get(opts, :conn, :read)
    executor = Keyword.get(opts, :executor, &Query.execute/2)

    execute_all(
      compiled,
      ctx,
      &executor.(&1, conn: conn, query_id: &2),
      cache_opts(opts, prep, ctx, conn),
      nil
    )
  end

  # every kind: `cached` when every statement came from the cache, `computed_at` of the oldest of them
  defp cache_meta(shaped, results) do
    metas = Enum.map(results, & &1.meta)

    meta =
      case for(%{computed_at: at} <- metas, do: at) do
        [] -> %{cached: false}
        ats -> %{cached: Enum.all?(metas, & &1[:cached]), computed_at: Enum.min(ats, DateTime)}
      end

    Map.update!(shaped, :meta, &Map.merge(&1, meta))
  end

  @slots Ket.Insights.Slots

  @doc false
  # the concurrency slots (02 §10.5): one registry entry per running statement, gone when its process dies;
  # the result cache (`Ket.Insights.Cache`), the async handles and the dashboard run cache (`TileCache`)
  def child_spec(_) do
    children =
      [Registry.child_spec(keys: :duplicate, name: @slots) | Cache.child_specs()] ++
        Async.child_specs() ++ [Ket.Insights.TileCache]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    }
  end

  defp cache_opts(exec, prep, ctx, conn) do
    if mode = exec[:cache] do
      ttl = Cache.ttl(prep, ctx.now)
      now_ms = DateTime.to_unix(ctx.now, :millisecond)

      %{
        refresh: mode in [:refresh, :background],
        ttl: ttl,
        now: ctx.now,
        env_id: ctx.env_id,
        conn: conn,
        config_version: exec[:config_version],
        now_bucket: if(Cache.relative?(prep), do: div(now_ms + offset_ms(ctx.now, prep), ttl))
      }
    end
  end

  # relative ranges move at local midnight, so the 24 h clock bucket does too (offsets are whole 15 minutes, so
  # the 30 s and 5 min buckets are unchanged)
  defp offset_ms(now, %{timezone: tz}) when is_binary(tz) do
    case DateTime.shift_zone(now, tz) do
      {:ok, l} -> (l.utc_offset + l.std_offset) * 1000
      _ -> 0
    end
  end

  defp offset_ms(_, _), do: 0

  defp execute_all(compiled, ctx, execute, cache, inc) do
    compiled
    |> Task.async_stream(
      &execute_one(&1, ctx, execute, cache, inc),
      timeout: :infinity,
      # one request never queues on its own statements past the per-env slot limit
      max_concurrency: ctx.limits.max_env_concurrency,
      ordered: true
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, r}}, {:ok, acc} -> {:cont, {:ok, [r | acc]}}
      {:ok, {:error, e}}, _ -> {:halt, {:error, e}}
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp execute_one(c, ctx, execute, cache, inc) do
    id = query_id(ctx, c)
    run = fn -> with_slot(ctx, fn -> execute.(c, id) end) end

    run =
      if inc && c.period == :current,
        do: fn -> Incremental.run(inc.key, run, inc.tail, inc.unit, ctx.now, ctx.env_id) end,
        else: run

    if cache do
      # nobody waiting any more: stop the statement in ClickHouse too
      abandon = fn -> kill(cache.conn, id) end
      Cache.fetch(Cache.key(ctx.env_id, c, cache), run, Map.put(cache, :on_abandon, abandon))
    else
      run.()
    end
  end

  defp kill(conn, id), do: Ket.Analytics.cancel(id, conn: conn)

  # unique per statement across nodes: a script's calls share one request id, a client may send its own, other
  # nodes (and test VMs) count unique_integer from the same start, and ClickHouse rejects a running id
  defp query_id(ctx, c),
    do:
      "#{ctx.request_id || "ins"}-#{c.period}-#{System.unique_integer([:positive])}-" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  @doc false
  # also `Ket.Insights.SQL`: `ctx` needs `env_id` and `limits`
  def with_slot(ctx, fun) do
    deadline = System.monotonic_time(:millisecond) + ctx.limits.queue_wait_ms

    with :ok <- acquire(ctx, deadline) do
      try do
        fun.()
      after
        release(ctx)
      end
    end
  end

  # register first, then count: two racing callers may both back off, but the limit is never exceeded
  defp acquire(ctx, deadline) do
    {:ok, _} = Registry.register(@slots, {:env, ctx.env_id}, nil)
    {:ok, _} = Registry.register(@slots, :node, nil)

    cond do
      Registry.count_match(@slots, {:env, ctx.env_id}, :_) <= ctx.limits.max_env_concurrency and
          Registry.count_match(@slots, :node, :_) <= ctx.limits.max_node_concurrency ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        release(ctx)
        {:error, %{Error.new(:query_concurrency, "too many concurrent queries") | status: 429}}

      true ->
        release(ctx)
        Process.sleep(10 + :rand.uniform(40))
        acquire(ctx, deadline)
    end
  end

  defp release(ctx) do
    Registry.unregister(@slots, {:env, ctx.env_id})
    Registry.unregister(@slots, :node)
  end

  # ---- timezone check for the rollup planner ----

  # Hourly rollups answer day-and-longer buckets only where every UTC offset since 2000 is a whole number
  # of hours. ClickHouse owns the tz database, so ask it once per timezone and remember the answer.
  defp rollup_tz(%{rollup_tz_ok: true} = ctx, _, _), do: {:ok, ctx}

  defp rollup_tz(ctx, %{timezone: "UTC"}, _), do: {:ok, %{ctx | rollup_tz_ok: true}}

  defp rollup_tz(ctx, %{timezone: tz}, conn) do
    key = {__MODULE__, :whole_hour, tz}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        sql = """
        SELECT countIf(#{Ket.Analytics.dialect().tz_offset("x", "{tz:String}")} % 3600 != 0)
        FROM (SELECT arrayJoin(range(946684800, 2208988800, 604800)) AS x)
        """

        case Ket.Analytics.query({sql, %{"tz" => tz}}, conn: conn, settings: [readonly: 2]) do
          {:ok, %{rows: [[n]]}} ->
            :persistent_term.put(key, n == 0)
            {:ok, %{ctx | rollup_tz_ok: n == 0}}

          {:error, %Ket.Analytics.Error{}} ->
            {:error, Error.new(:invalid_input, "unknown timezone", %{timezone: tz})}

          {:error, e} ->
            {:error, Error.ch_unavailable(__MODULE__, e)}
        end

      ok ->
        {:ok, %{ctx | rollup_tz_ok: ok}}
    end
  end

  # ---- shaping ----

  defp shape(%{kind: "funnel"} = ast, prep, pairs),
    do: Funnels.shape(ast, prep, pairs)

  defp shape(%{kind: "funnel_correlation"} = ast, prep, pairs),
    do: Correlation.shape(ast, prep, pairs)

  defp shape(%{kind: "stickiness"} = ast, prep, pairs), do: Stickiness.shape(ast, prep, pairs)
  defp shape(%{kind: "lifecycle"} = ast, prep, pairs), do: Lifecycle.shape(ast, prep, pairs)
  defp shape(%{kind: "paths"} = ast, prep, pairs), do: Paths.shape(ast, prep, pairs)
  defp shape(%{kind: "time_heatmap"} = ast, prep, pairs), do: TimeHeatmap.shape(ast, prep, pairs)

  defp shape(%{kind: "retention"} = ast, prep, pairs),
    do: Retention.shape(ast, prep, pairs, &meta/3)

  defp shape(ast, prep, [{cur, res} | rest]) do
    series = shape_series(ast, res)

    %{
      kind: ast.kind,
      interval: prep.interval,
      timezone: prep.timezone,
      series: series,
      formula: formula(prep.formula, ast, series),
      compare: compare(ast, rest),
      meta: meta(ast, cur.plans, res)
    }
  end

  defp compare(ast, [{_, prev}]), do: shape_series(ast, prev)
  defp compare(_, []), do: nil

  defp meta(ast, plans, %Result{meta: m}) do
    Map.merge(m, %{
      plans: plans,
      rollup: if(:rollup in plans, do: "event_hourly"),
      sampled: ast.sampling,
      cached: Map.get(m, :cached, false)
    })
  end

  defp shape_series(ast, %Result{rows: rows}) do
    rows
    |> Enum.group_by(fn [s, bd | _] -> {s, bd} end)
    |> Enum.map(fn {{s, bd}, rs} ->
      spec = Enum.at(ast.series, s)
      data = rs |> Enum.sort_by(fn [_, _, ts | _] -> ts end) |> Enum.map(&point(&1, spec.math))

      %{
        series: s,
        label: spec.label || label(spec),
        event: spec.event,
        math: spec.math,
        breakdown: if(ast.breakdown, do: bd),
        total: if(spec.math in @additive, do: total(data)),
        data: data
      }
    end)
    |> Enum.sort_by(fn r ->
      {r.series, r.breakdown == "$other", -(r.total || 0), r.breakdown || ""}
    end)
  end

  # a Float64 sum can overflow; the total is then unknown, not an error
  defp total(data) do
    data |> Enum.map(& &1.value) |> Enum.reject(&is_nil/1) |> Enum.sum()
  rescue
    ArithmeticError -> nil
  end

  defp label(%{event: e, math: "total"}), do: e
  defp label(%{event: e, math: m, prop: nil}), do: "#{e} (#{m})"
  defp label(%{event: e, math: m, prop: p}), do: "#{e} (#{m} of #{p})"

  defp point([_, _, ts, bucket, v], math) do
    %{
      bucket: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, bucket, "\\1:\\2"),
      ts: ts,
      value: value(v, math)
    }
  end

  defp value(nil, math) when math in @counting, do: 0
  defp value(v, math) when math in @counting and is_float(v), do: round(v)
  defp value(v, _), do: v

  defp formula(nil, _, _), do: nil

  defp formula(f, ast, series) do
    series
    |> Enum.group_by(& &1.breakdown)
    |> Enum.map(fn {bd, group} ->
      by_series = Map.new(group, &{&1.series, Map.new(&1.data, fn p -> {p.ts, p} end)})
      anchor = Enum.min_by(group, & &1.series)

      data = for p <- anchor.data, do: formula_point(f, by_series, p)
      %{label: ast.formula, breakdown: bd, data: data}
    end)
    |> Enum.sort_by(&{&1.breakdown == "$other", &1.breakdown || ""})
  end

  defp formula_point(f, by_series, p) do
    letters = f |> Formula.vars() |> Enum.uniq()
    env = Map.new(letters, &{&1, get_in(by_series, [Validate.letter_index(&1), p.ts, :value])})
    %{bucket: p.bucket, ts: p.ts, value: Formula.eval(f, env)}
  end
end
