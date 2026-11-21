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
  use Boundary, deps: [Ket.Query, Ket.Error], exports: [SQL]

  alias Ket.Error
  alias Ket.Insights.{Cache, Correlation, Funnels, Lifecycle, Paths, Stickiness}
  alias Ket.Query
  alias Ket.Query.{Formula, Result, Validate}

  @counting ~w(total dau wau mau unique_users unique_sessions)
  @additive ~w(total sum)

  @doc """
  Runs an insight. `opts`: the `Ket.Query.Ctx` fields (`:env_id` is required) plus `:conn` (default
  `Ket.CH.Read`), `:cache` (`true`, `:refresh` to skip the read and store the new result, default `false`;
  `Ket.Insights.Cache`), `:config_version` (the env's, part of the cache key) and `:executor` (default
  `Ket.Query.execute/2`; tests stub ClickHouse with it).
  """
  @spec run(map | Ket.Query.Ast.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def run(ast, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, Ket.CH.Read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, ast, prep, ctx} <- Query.prepare(ast, ctx_opts),
         {:ok, ctx} <- rollup_tz(ctx, prep, conn),
         # the plan depends on ctx.rollup_tz_ok, so re-plan with it
         {:ok, compiled} <- Query.compile_prepared(ast, prep, ctx),
         {:ok, results} <-
           execute_all(
             compiled,
             ctx,
             &executor.(&1, conn: conn, query_id: &2),
             cache_opts(exec, prep, ctx)
           ) do
      {:ok, ast |> shape(prep, Enum.zip(compiled, results)) |> cache_meta(results)}
    end
  end

  @doc """
  Runs the web analytics tiles (`Ket.Query.Web`, shaped by `Ket.Insights.Web`). Same options as `run/2`.
  """
  @spec web(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def web(query, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, Ket.CH.Read)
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
             cache_opts(exec, prep, ctx)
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
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, Ket.CH.Read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, compiled, ctx} <- Query.Web.compile_live(query, ctx_opts),
         {:ok, results} <-
           execute_all(compiled, ctx, &executor.(&1, conn: conn, query_id: &2), nil) do
      minutes = Map.get(query, :minutes) || Map.get(query, "minutes") || 5
      {:ok, Ket.Insights.Web.shape_live(minutes, Enum.zip(compiled, results))}
    end
  end

  @doc """
  Release adoption (02 §3.3, `Ket.Query.Web.compile_releases/2`, shaped by
  `Ket.Insights.Web.shape_releases/2`). Same options as `run/2`.
  """
  @spec release_adoption(map, keyword) :: {:ok, map} | {:error, Error.t()}
  def release_adoption(query, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    conn = Keyword.get(exec, :conn, Ket.CH.Read)
    executor = Keyword.get(exec, :executor, &Query.execute/2)

    with {:ok, compiled, prep, ctx} <- Query.Web.compile_releases(query, ctx_opts),
         {:ok, results} <-
           execute_all(
             compiled,
             ctx,
             &executor.(&1, conn: conn, query_id: &2),
             cache_opts(exec, prep, ctx)
           ) do
      {:ok,
       prep
       |> Ket.Insights.Web.shape_releases(Enum.zip(compiled, results))
       |> cache_meta(results)}
    end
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
  # and the result cache (`Ket.Insights.Cache`)
  def child_spec(_) do
    children = [Registry.child_spec(keys: :duplicate, name: @slots) | Cache.child_specs()]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    }
  end

  defp cache_opts(exec, prep, ctx) do
    if mode = exec[:cache] do
      ttl = Cache.ttl(prep, ctx.now)
      now_ms = DateTime.to_unix(ctx.now, :millisecond)

      %{
        refresh: mode == :refresh,
        ttl: ttl,
        now: ctx.now,
        config_version: exec[:config_version],
        now_bucket: if(Cache.relative?(prep), do: div(now_ms, ttl))
      }
    end
  end

  defp execute_all(compiled, ctx, execute, cache) do
    compiled
    |> Task.async_stream(
      &execute_one(&1, ctx, execute, cache),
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

  defp execute_one(c, ctx, execute, cache) do
    # unique per statement: a script's calls share one request id, and ClickHouse rejects a running id
    id =
      if ctx.request_id,
        do: "#{ctx.request_id}-#{c.period}-#{System.unique_integer([:positive])}"

    run = fn -> with_slot(ctx, fn -> execute.(c, id) end) end
    if cache, do: Cache.fetch(Cache.key(ctx.env_id, c, cache), run, cache), else: run.()
  end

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
        SELECT countIf(timeZoneOffset(toDateTime(x, {tz:String})) % 3600 != 0)
        FROM (SELECT arrayJoin(range(946684800, 2208988800, 604800)) AS x)
        """

        case Ch.query(conn, sql, %{"tz" => tz}, settings: [readonly: 2]) do
          {:ok, %{rows: [[n]]}} ->
            :persistent_term.put(key, n == 0)
            {:ok, %{ctx | rollup_tz_ok: n == 0}}

          {:error, %Ch.Error{}} ->
            {:error, Error.new(:invalid_input, "unknown timezone", %{timezone: tz})}

          {:error, _} ->
            {:error, Error.new(:unavailable, "analytics store unavailable")}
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

  # retention: one row per cohort; cells of periods that have not started yet are nil
  defp shape(%{kind: "retention"} = ast, prep, [{cur, %Result{rows: rows} = res}]) do
    n = ast.retention.periods
    [start | rest] = ast.series

    cohorts = for row <- rows, do: cohort_row(row, n)

    %{
      kind: "retention",
      interval: prep.interval,
      timezone: prep.timezone,
      retention_type: ast.retention.type,
      periods: n,
      start_event: start.event,
      return_event: List.first(rest, start).event,
      cohorts: cohorts,
      meta: meta(ast, cur.plans, res)
    }
  end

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

  # `started`: periods begun by now; the last of them is still running, so its cell is `incomplete`
  defp cohort_row([ts, cohort, started, cnt], n) do
    size = Enum.at(cnt, 0, 0)

    data =
      for k <- 0..(n - 1) do
        users = if k < started, do: Enum.at(cnt, k, 0)
        pct = if users && size > 0, do: Float.round(users * 100 / size, 2)
        %{period: k, users: users, pct: pct, incomplete: k == started - 1}
      end

    %{cohort: iso_offset(cohort), ts: ts, size: size, data: data}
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

  defp iso_offset(s), do: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, s, "\\1:\\2")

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
