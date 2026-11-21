defmodule Ket.Query.Funnels do
  @moduledoc """
  Funnel compiler (02 §10.3). The steps are the AST's `series`, counted by canonical user (`ket_canon`, §8.5).

  A user enters with a first-step event in the date range; later steps may happen up to `window` after the
  attempt's first step (inclusive), so events are read up to `to + window`. Orders:

    * `ordered` - steps in order, other events allowed in between;
    * `strict` - each step must be the user's very next event (all events of entering users are read).
      "Next" is among the events that pass the global filters (`filters`, bots, test accounts): an event
      those remove does not break the funnel;
    * `unordered` - per step the user's first matching event (`minIf`, as the plan chooses); the user reaches
      as many steps as fall within the window of the earliest one.

  Ordered and strict run one `arrayFold` over the user's time-sorted events instead of `windowFunnel`, because
  exclusions and time-to-convert need the timestamps of the attempt that got furthest, which `windowFunnel`
  does not return. It keeps the same greedy rule (a newer first step restarts the attempt, so the latest start
  wins) and the same inclusive window. Per level `i` the state holds the live attempt that reached step `i` and
  the last attempt that ever did (`reached`), so an exclusion or a strict break never un-reaches a step.
  Events with the same millisecond count as in step order (there is no finer ingest order to break ties).

  Sampling (`SAMPLE` is by `distinct_id`) samples each id of a merged user on its own, so with `sampling` a
  sequence that spans an anonymous and an identified id can lose steps; later steps are biased down.

  Breakdown values are attributed to the user's first first-step event (`argMinIf`, §10.3); for user
  properties, to the user. The top `limit` values by entered users are kept and the rest fold into `$other`.

  Output: one row per breakdown value `bd` (`''` without breakdown) with `counts` (users per step),
  `avg_t` and `med_t` (seconds from the previous step, per step from the second; NULL when nobody converted).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Groups, Limits, Params, Prop, Range}

  @state "Array(Tuple(Array(UInt64), Array(UInt64)))"

  # ---- validation (called from Ket.Query.Validate) ----

  @doc "Funnel-only checks. Returns the normalized `funnel` options: `%{order, window: {value, unit}, window_ms, exclusions}`."
  @spec check(Ast.t(), [map], map) :: {:ok, map} | {:error, Error.t()}
  def check(%Ast{} = ast, steps, limits) do
    f = ast.funnel || %{order: nil, window: nil, exclusions: nil}
    order = f.order || "ordered"
    w = f.window || %{value: 14, unit: "day"}
    window_ms = w.value * Range.unit_secs(w.unit) * 1000

    with :ok <- steps_ok(ast, steps),
         :ok <- window_ok(window_ms, limits),
         {:ok, ex} <- exclusions(f.exclusions || [], order, length(steps), limits) do
      {:ok, %{order: order, window: {w.value, w.unit}, window_ms: window_ms, exclusions: ex}}
    end
  end

  defp steps_ok(ast, steps) do
    cond do
      length(steps) < 2 -> bad("a funnel needs at least 2 steps")
      Enum.any?(steps, &(&1.math != "total")) -> bad("funnel steps take no math")
      ast.formula != nil -> bad("funnels take no formula")
      true -> :ok
    end
  end

  defp window_ok(ms, limits) do
    if ms > limits.max_range_days * 86_400_000,
      do:
        bad("funnel window over #{limits.max_range_days} days", %{
          max_range_days: limits.max_range_days
        }),
      else: :ok
  end

  defp exclusions([], _, _, _), do: {:ok, []}
  defp exclusions(_, "unordered", _, _), do: bad("unordered funnels take no exclusions")

  defp exclusions(ex, _, n, limits) do
    if length(ex) > limits.max_series do
      bad("more than #{limits.max_series} exclusions", %{max_series: limits.max_series})
    else
      ex |> Enum.with_index() |> map_ok(&exclusion(&1, n, limits))
    end
  end

  defp exclusion({e, i}, n, limits) do
    from = e.from_step || 0
    to = e.to_step || n - 1

    with true <- from < to and to < n,
         {:ok, filters} <- filters(e.filters || [], limits) do
      {:ok, %{event: e.event, filters: filters, from_step: from, to_step: to}}
    else
      false -> bad("exclusion needs 0 <= from_step < to_step < #{n}", %{exclusion: i})
      error -> error
    end
  end

  defp filters(fs, limits) do
    if length(fs) > limits.max_filters,
      do: bad("more than #{limits.max_filters} filters", %{max_filters: limits.max_filters}),
      else: map_ok(fs, &Filter.check(&1, limits))
  end

  defp map_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, acc ++ [y]}}
        error -> {:halt, error}
      end
    end)
  end

  defp bad(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}

  # ---- compilation ----

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    {with_sql, per_user, params} = outcome(ast, prep, ctx, period)
    n = length(ast.series)
    top = if ast.breakdown, do: ast.breakdown.limit, else: 1

    sql = """
    WITH #{with_sql}
    SELECT if(rk <= #{top}, bd, '$other') AS bdv,
           [#{join(for k <- 1..n, do: "toUInt64(sum(c#{k}))")}] AS counts,
           [#{join(for k <- 2..n, do: "if(sum(c#{k}) = 0, NULL, sum(s#{k}) / sum(c#{k}))")}] AS avg_t,
           [#{join(for k <- 2..n, do: "if(sum(c#{k}) = 0, NULL, quantileIfMerge(0.5)(q#{k}))")}] AS med_t
    FROM (
      SELECT bd, row_number() OVER (ORDER BY c1 DESC, bd ASC) AS rk,
             #{join(for k <- 1..n, do: "countIf(level >= #{k}) AS c#{k}")},
             #{join(for k <- 2..n, do: "sumIf(d#{k}, level >= #{k}) AS s#{k}, quantileIfState(0.5)(d#{k}, level >= #{k}) AS q#{k}")}
      FROM (
        SELECT bd, level,
               #{join(for k <- 2..n, do: "(toInt64(times[#{k}]) - toInt64(times[#{k - 1}])) / 1000 AS d#{k}")}
        FROM (#{per_user})
      )
      GROUP BY bd
    )
    GROUP BY bdv
    ORDER BY bdv = '$other', sum(c1) DESC, bdv
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :funnel,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: prep.interval,
       timezone: prep.timezone,
       plans: [:raw]
     }}
  end

  @doc """
  The per-user funnel outcome, shared with `Ket.Query.Correlation`: `{with_sql, per_user_sql, params}`, where
  `per_user_sql` returns one row per entering canonical user: `u`, `bd` (breakdown value, `''` without one),
  `level` (steps reached, >= 1) and `times` (ms of each reached step). `with_sql` defines `from_ts`, `to_ts`.
  """
  @spec outcome(Ast.t(), map, Ctx.t(), :current | :previous) ::
          {String.t(), String.t(), Params.t()}
  def outcome(%Ast{funnel: f} = ast, prep, %Ctx{} = ctx, period) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)

    {raw, params} = Enum.map_reduce(ast.series, params, &cond_sql(&1, ctx, &2))
    {excl, params} = Enum.map_reduce(f.exclusions, params, &cond_sql(&1, ctx, &2))
    # entering: the first step must happen in the date range
    steps = List.update_at(raw, 0, fn {e, c} -> {e, "(#{c} AND ts < to_ts)"} end)
    {where, params} = where(ast, prep, ctx, f, raw ++ excl, params)
    bdx = bd_expr(ast.breakdown, ctx)

    {inner, level, times} =
      if f.order == "unordered",
        do: unordered(ast, ctx, f, raw, bdx, where),
        else: sequential(ast, ctx, f, steps, excl, bdx, where)

    {per_user, params} = per_user(ast.breakdown, ctx, inner, level, times, params)
    {with_sql, per_user, params}
  end

  @doc "The funnel's event scope without the step-event filter: env, read range, bots, global and test filters."
  @spec scope_where(Ast.t(), map, Ctx.t(), Params.t()) :: {String.t(), Params.t()}
  def scope_where(%Ast{funnel: f} = ast, prep, ctx, params),
    do: where(ast, prep, ctx, %{f | order: "strict"}, [], params)

  # {bound event placeholder, `event = e AND <filters>`}
  defp cond_sql(s, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")
    {preds, params} = Enum.map_reduce(s.filters, params, &Filter.sql(&1, ctx, &2))
    {{e, Enum.join(["event = #{e}" | preds], " AND ")}, params}
  end

  defp where(ast, prep, ctx, f, conds, params) do
    base = [
      "env_id = {env:UUID}",
      "ts >= from_ts",
      "ts < to_ts + toIntervalMillisecond(#{f.window_ms})"
    ]

    # strict reads every event of the user: any event that is not the next step breaks the attempt
    base =
      if f.order == "strict",
        do: base,
        else: base ++ ["event IN (#{conds |> Enum.map(&elem(&1, 0)) |> join()})"]

    base = if ast.exclude_bots, do: base ++ ["is_bot = 0"], else: base
    base = base ++ Groups.actor_where(ctx)
    {preds, params} = Enum.map_reduce(ast.filters, params, &Filter.sql(&1, ctx, &2))

    {tests, params} =
      if ast.exclude_test_accounts do
        Enum.map_reduce(prep.test_filters, params, fn tf, params ->
          {sql, params} = Filter.sql(tf, ctx, params)
          {"NOT (#{sql})", params}
        end)
      else
        {[], params}
      end

    {Enum.join(base ++ preds ++ tests, "\n      AND "), params}
  end

  # event/group-scope breakdown value of an event row; user scope (and a group property, keyed by the
  # group key here) is joined per user in `per_user/6`
  defp bd_expr(%{scope: "group", group_type: t}, ctx) when is_binary(t),
    do: "group_#{Groups.index!(ctx, t)}"

  defp bd_expr(%{scope: scope, prop: prop}, _ctx) when scope != "user" do
    {:ok, ref} = Prop.resolve(scope, prop)
    {sx, _, _} = Prop.exprs(ref)
    sx
  end

  defp bd_expr(_, _), do: nil

  defp tbl(ctx, %{sampling: nil}), do: "#{ctx.database}.events"
  # the fraction is a validated float: SAMPLE needs a literal, not a param
  defp tbl(ctx, %{sampling: s}), do: "#{ctx.database}.events SAMPLE #{s}"

  defp bd_col(nil, _), do: "'' AS b0"
  defp bd_col(bdx, c), do: "argMinIf(#{bdx}, ts, #{c}) AS b0"

  # ordered and strict: an arrayFold state machine over (ts_ms, step/exclusion bitmask), see the moduledoc.
  # Only users with a first step in the range are read (memory scales with entering users, not all users);
  # strict also drops each non-step event that follows another one, since a run of them breaks an attempt
  # exactly like a single one, so its per-user array holds at most about twice the user's step events.
  defp sequential(ast, ctx, f, steps, excl, bdx, where) do
    n = length(steps)
    c0 = steps |> hd() |> elem(1)
    canon = Groups.actor(ctx)

    mask =
      (steps ++ excl)
      |> Enum.with_index()
      |> Enum.map_join(" + ", fn {{_, c}, b} -> "if(#{c}, #{Bitwise.bsl(1, b)}, 0)" end)

    levels = for i <- 1..n, do: level_sql(i, f, n)

    rows = """
            SELECT #{canon} AS u, ts, toUInt32(#{mask}) AS m, #{bdx || "''"} AS bv
            FROM #{tbl(ctx, ast)}
            WHERE #{where}
              AND #{canon} IN (SELECT #{canon} FROM #{tbl(ctx, ast)} WHERE #{where} AND #{c0})
    """

    rows =
      if f.order == "strict",
        do: """
              SELECT u, ts, m, bv FROM (
                SELECT u, ts, m, bv, lagInFrame(m, 1, 0) OVER
                  (PARTITION BY u ORDER BY ts, m ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS pm
                FROM (#{rows})
              ) WHERE m != 0 OR pm != 0
        """,
        else: rows

    inner = """
          SELECT u, argMinIf(bv, ts, bitTest(m, 0)) AS b0,
            arrayFold((acc, x) -> [#{join(levels)}],
              arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m))),
              arrayResize(CAST([], '#{@state}'), #{n})) AS st
          FROM (#{rows})
          GROUP BY u
          HAVING countIf(bitTest(m, 0)) > 0
    """

    {inner, "arrayCount(c -> notEmpty(c.2), st)", "st[level].2"}
  end

  # new (live, reached) for level i (1-based; level i = step i - 1 done)
  defp level_sql(i, f, n) do
    t = "tupleElement(x, 1)"
    m = "tupleElement(x, 2)"
    live = &"tupleElement(acc[#{&1}], 1)"

    keep =
      cond do
        f.order == "strict" ->
          "[]"

        (xm = excl_mask(i, f.exclusions, n)) > 0 ->
          "if(bitAnd(#{m}, #{xm}) != 0, [], #{live.(i)})"

        true ->
          live.(i)
      end

    nc =
      if i == 1,
        do: "if(bitTest(#{m}, 0), [#{t}], #{keep})",
        else:
          "if(bitTest(#{m}, #{i - 1}) AND notEmpty(#{live.(i - 1)}) AND #{t} <= #{live.(i - 1)}[1] + #{f.window_ms}, " <>
            "arrayPushBack(#{live.(i - 1)}, #{t}), #{keep})"

    "(#{nc} AS fl#{i}, if(notEmpty(fl#{i}), fl#{i}, tupleElement(acc[#{i}], 2)))"
  end

  # exclusion bits that break a live attempt at level i: those between step from_step and to_step
  defp excl_mask(i, exclusions, n) do
    exclusions
    |> Enum.with_index()
    |> Enum.filter(fn {e, _} -> e.from_step + 1 <= i and i <= e.to_step end)
    |> Enum.reduce(0, fn {_, j}, acc -> Bitwise.bor(acc, Bitwise.bsl(1, n + j)) end)
  end

  # shortcut: per step only the user's first matching event counts (02 §10.3 minIf); a user whose steps all
  # happen together only after a later repeat of a step is under-counted. Upgrade to a per-start scan if needed.
  defp unordered(ast, ctx, f, steps, bdx, where) do
    any = Enum.map_join(steps, " OR ", &elem(&1, 1))
    firsts = for {_, c} <- steps, do: "minIf(toUInt64(toUnixTimestamp64Milli(ts)), #{c})"

    inner = """
          SELECT #{Groups.actor(ctx)} AS u, #{bd_col(bdx, "(#{any})")},
            [#{join(firsts)}] AS firsts,
            arrayMin(arrayFilter(t -> t > 0, firsts)) AS anchor,
            arrayFilter(t -> t > 0 AND t <= anchor + #{f.window_ms}, firsts) AS hits
          FROM #{tbl(ctx, ast)}
          WHERE #{where}
          GROUP BY u
          HAVING anchor > 0 AND anchor < toUInt64(toUnixTimestamp64Milli(to_ts))
    """

    {inner, "length(hits)", "arraySort(hits)"}
  end

  # per user: breakdown value `bd` ('$none' when missing), `level` (steps reached) and `times` (step ms)
  defp per_user(%{scope: "user", prop: prop}, ctx, inner, level, times, params) do
    {sub, params} = Filter.user_prop_sql(ctx, params, prop, "ub_u", "ub_sx")

    {"""
     SELECT p.u AS u, if(ifNull(ub.ub_sx, '') = '', '$none', ub.ub_sx) AS bd, #{level} AS level, #{times} AS times
         FROM (#{inner}) AS p LEFT JOIN (#{sub}) AS ub ON p.u = ub.ub_u
     """, params}
  end

  defp per_user(%{scope: "group", group_type: t, prop: prop}, ctx, inner, level, times, params)
       when is_binary(t) do
    {sub, params} = Groups.prop_sql(ctx, params, Groups.index!(ctx, t), prop, "gb_g", "gb_sx")

    {"""
     SELECT if(ifNull(gb.gb_sx, '') = '', '$none', gb.gb_sx) AS bd, #{level} AS level, #{times} AS times
         FROM (#{inner}) AS p LEFT JOIN (#{sub}) AS gb ON p.b0 = gb.gb_g
     """, params}
  end

  defp per_user(breakdown, _ctx, inner, level, times, params) do
    bd = if breakdown, do: "if(b0 = '', '$none', b0)", else: "''"
    {"SELECT u, #{bd} AS bd, #{level} AS level, #{times} AS times FROM (#{inner})", params}
  end

  defp join(list), do: Enum.join(list, ", ")
end
