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

  `breakdown_attribution` (PostHog's attribution types) picks the event the value is read from: `first_touch`
  (default, above), `last_touch` (the event of the last step the user's furthest attempt reached) or `step`
  (`attribution_step`'s event in that attempt; `$none` when the attempt did not reach it). Unordered funnels
  read a step's value from the user's first event of that step. User properties are per user either way.

  `viz` (default `steps`) picks the statement:

    * `steps` - one row per breakdown value `bd` (`''` without breakdown) with `counts` (users per step),
      `avg_t` and `med_t` (seconds from the previous step, per step from the second; NULL when nobody
      converted);
    * `time_to_convert` - the histogram of seconds from step `from_step` (default 0) to `to_step` (default
      the last) of the users who reached `to_step`: `bins` (default 10) equal bins from the fastest to the
      slowest, or fixed `bin_seconds` bins from 0. Rows `[bin, users, low, width, avg, median]`;
    * `trends` - per `interval` bucket of the furthest attempt's first step (breakdown values as in
      `steps`), `entered` (users who reached `from_step`) and `converted` (reached `to_step`). Rows
      `[bd, ts, bucket, entered, converted]`, every bucket of the range filled.
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Groups, Limits, Params, Prop, Range}

  # ---- validation (called from Ket.Query.Validate) ----

  @doc """
  Funnel-only checks. Returns the normalized `funnel` options: `%{order, window: {value, unit}, window_ms,
  exclusions, viz, from_step, to_step, bins, bin_seconds, attribution, attribution_step}`.
  """
  @spec check(Ast.t(), [map], map) :: {:ok, map} | {:error, Error.t()}
  def check(%Ast{} = ast, steps, limits) do
    n = length(steps)
    o = options(ast.funnel || %Ast.Funnel{}, n)

    with :ok <- steps_ok(ast, steps),
         :ok <- window_ok(o.window_ms, limits),
         :ok <- steps_range(o.from_step, o.to_step, n),
         :ok <- viz_ok(o.viz, ast),
         :ok <- attribution_ok(o.attribution, o.attribution_step, n),
         {:ok, ex} <- exclusions(o.exclusions, o.order, n, limits) do
      {:ok, %{o | exclusions: ex}}
    end
  end

  @defaults %{
    order: "ordered",
    window: %{value: 14, unit: "day"},
    exclusions: [],
    viz: "steps",
    from_step: 0,
    bins: 10,
    breakdown_attribution: "first_touch"
  }

  defp options(f, n) do
    f =
      Map.merge(@defaults, f |> Map.delete(:__struct__) |> Map.reject(fn {_, v} -> is_nil(v) end))

    w = f.window

    %{
      order: f.order,
      window: {w.value, w.unit},
      window_ms: w.value * Range.unit_secs(w.unit) * 1000,
      exclusions: f.exclusions,
      viz: f.viz,
      from_step: f.from_step,
      to_step: Map.get(f, :to_step, n - 1),
      bins: f.bins,
      bin_seconds: f[:bin_seconds],
      attribution: f.breakdown_attribution,
      attribution_step: f[:attribution_step]
    }
  end

  defp steps_range(from, to, n) do
    if from < to and to < n,
      do: :ok,
      else: bad("funnel needs 0 <= from_step < to_step < #{n}")
  end

  defp viz_ok("time_to_convert", %{breakdown: b}) when b != nil,
    do: bad("funnel viz time_to_convert takes no breakdown")

  defp viz_ok(_, _), do: :ok

  defp attribution_ok("step", k, n) when is_integer(k) and k < n, do: :ok

  defp attribution_ok("step", _, n),
    do: bad("breakdown_attribution step needs attribution_step < #{n}")

  defp attribution_ok(_, nil, _), do: :ok
  defp attribution_ok(_, _, _), do: bad("attribution_step needs breakdown_attribution step")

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
    sql = viz_sql(ast.funnel.viz, ast, prep, with_sql, per_user)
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

  defp viz_sql("time_to_convert", ast, _prep, with_sql, per_user) do
    %{from_step: a, to_step: b, bins: bins, bin_seconds: bs} = ast.funnel

    {low, width, bin} =
      if bs,
        do: {"0", "#{bs}", "toInt64(floor(d / #{bs}))"},
        else:
          {"mn", "greatest(1, ceil((mx - mn) / #{bins}))",
           "least(toInt64(floor((d - mn) / w)), #{bins - 1})"}

    """
    WITH #{with_sql}
    SELECT bin, toUInt64(count()) AS users, any(lo) AS low, any(w) AS width, any(av) AS avg_d, any(md) AS med_d
    FROM (
      SELECT d, lo, w, #{bin} AS bin, av, md FROM (
        SELECT d, mn, #{low} AS lo, #{width} AS w, av, md FROM (
          SELECT d, min(d) OVER () AS mn, max(d) OVER () AS mx, avg(d) OVER () AS av,
                 quantile(0.5)(d) OVER () AS md
          FROM (
            SELECT (toInt64(times[#{b + 1}]) - toInt64(times[#{a + 1}])) / 1000 AS d
            FROM (#{per_user})
            WHERE level >= #{b + 1}
          )
        )
      )
    )
    GROUP BY bin
    ORDER BY bin
    """
  end

  defp viz_sql("trends", ast, prep, with_sql, per_user) do
    %{from_step: a, to_step: b} = ast.funnel
    top = if ast.breakdown, do: ast.breakdown.limit, else: 1
    first = "fromUnixTimestamp64Milli(toInt64(times[1]), 'UTC')"

    body = """
      SELECT bdv, b, toUInt64(countIf(level >= #{a + 1})) AS entered,
             toUInt64(countIf(level >= #{b + 1})) AS converted
      FROM (
        SELECT if(rk <= #{top}, bd, '$other') AS bdv, b, level FROM (
          SELECT bd, b, level, dense_rank() OVER (ORDER BY bc DESC, bd ASC) AS rk FROM (
            SELECT bd, #{Range.bucket_sql(prep.interval, first)} AS b, level,
                   count() OVER (PARTITION BY bd) AS bc
            FROM (#{per_user})
          )
        )
      )
      GROUP BY bdv, b\
    """

    filled =
      Ket.Analytics.dialect().fill(
        body,
        [{"bdv", "''"}],
        "b",
        Range.interval_sql(prep.interval),
        [{"entered", "0"}, {"converted", "0"}],
        "\n  "
      )

    """
    WITH #{with_sql}
    SELECT bdv, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
           entered, converted
    FROM (
    #{filled}
    )
    """
  end

  defp viz_sql("steps", ast, _prep, with_sql, per_user) do
    n = length(ast.series)
    top = if ast.breakdown, do: ast.breakdown.limit, else: 1

    """
    WITH #{with_sql}
    SELECT if(rk <= #{top}, bd, '$other') AS bdv,
           [#{join(for k <- 1..n, do: "toUInt64(sum(c#{k}))")}] AS counts,
           [#{join(for k <- 2..n, do: "if(sum(c#{k}) = 0, NULL, sum(s#{k}) / sum(c#{k}))")}] AS avg_t,
           [#{join(for k <- 2..n, do: "if(sum(c#{k}) = 0, NULL, quantileIfMerge(0.5)(q#{k}))")}] AS med_t
    FROM (
      SELECT bd, row_number() OVER (ORDER BY countIf(level >= 1) DESC, bd ASC) AS rk,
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

    {inner, level, times, b0} =
      if f.order == "unordered",
        do: unordered(ast, ctx, f, raw, bdx, where),
        else: sequential(ast, ctx, f, steps, excl, bdx, where)

    # level, times, and the attributed breakdown value (which needs both)
    inner =
      "SELECT u, level, times, #{b0} AS b0 FROM (SELECT *, #{level} AS level, #{times} AS times FROM (#{inner}))"

    {per_user, params} = per_user(ast.breakdown, ctx, inner, "level", "times", params)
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
  defp tbl(ctx, %{sampling: s}), do: Ket.Analytics.dialect().sample("#{ctx.database}.events", s)

  defp bd_col(nil, _), do: "'' AS b_first"
  defp bd_col(bdx, c), do: "#{Ket.Analytics.dialect().arg_min(bdx, "ts", c)} AS b_first"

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

    # the breakdown value rides along with each event only when an attribution needs it
    {evs, b0} =
      case {bdx, f.attribution} do
        {nil, _} ->
          {"arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m)))", "b_first"}

        {_, "first_touch"} ->
          {"arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m)))", "b_first"}

        {_, "last_touch"} ->
          {"arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m, bv)))",
           "arrayFirst(x -> x.1 = times[level] AND bitTest(x.2, level - 1), evs).3"}

        {_, "step"} ->
          k = f.attribution_step

          {"arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m, bv)))",
           "if(level > #{k}, arrayFirst(x -> x.1 = times[#{k + 1}] AND bitTest(x.2, #{k}), evs).3, '')"}
      end

    b_first = Ket.Analytics.dialect().arg_min("bv", "ts", "bitTest(m, 0)")

    if Ket.Analytics.capabilities().fold == :udaf,
      do: udaf(f, n, rows, b_first, evs, b0),
      else: {
        """
              SELECT u, #{b_first} AS b_first, #{evs} AS evs,
                #{fold_sql(f, n)} AS st
              FROM (#{rows})
              GROUP BY u
              HAVING countIf(bitTest(m, 0)) > 0
        """,
        "arrayCount(c -> notEmpty(c.2), st)",
        "st[level].2",
        b0
      }
  end

  # Doris (11 §7.6): the `ket_funnel` UDAF runs the same state machine over each user's (ts_ms, mask) rows and
  # returns the furthest attempt's step times, so level = its length. Args: window ms, mode (0 ordered, 1 strict)
  # and the per-level exclusion masks (`excl_mask/3` for levels 1..n, comma-separated). `evs` rides along only
  # for an attribution that reads it.
  defp udaf(f, n, rows, b_first, evs, b0) do
    mode = if f.order == "strict", do: 1, else: 0
    masks = Enum.map_join(1..n, ",", &excl_mask(&1, f.exclusions, n))
    evs_col = if b0 == "b_first", do: "", else: " #{evs} AS evs,"

    {"""
           SELECT u, #{b_first} AS b_first,#{evs_col}
             ket_funnel(toInt64(toUnixTimestamp64Milli(ts)), toInt64(m), toInt64(#{f.window_ms}), toInt8(#{mode}), '#{masks}') AS st
           FROM (#{rows})
           GROUP BY u
           HAVING countIf(bitTest(m, 0)) > 0
     """, "length(st)", "st", b0}
  end

  @doc false
  # The ordered/strict state machine over `evs` (time-sorted `(ts_ms, mask)` tuples) for `n` steps and the
  # funnel options `f` (`order`, `window_ms`, `exclusions`); public for the oracle's differential test (11 §8).
  def fold_sql(f, n) do
    levels = for i <- 1..n, do: level_sql(i, f, n)
    d = Ket.Analytics.dialect()
    d.fold("(acc, x) -> [#{join(levels)}]", "evs", d.funnel_states(n))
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

    {first, fl} = Ket.Analytics.dialect().inline_alias(nc, "fl#{i}")
    "(#{first}, if(notEmpty(#{fl}), #{fl}, tupleElement(acc[#{i}], 2)))"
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
    # per step, the value of the user's first event of that step
    bvs = for {_, c} <- steps, do: Ket.Analytics.dialect().arg_min(bdx || "''", "ts", c)

    b0 =
      case f.attribution do
        "first_touch" ->
          "b_first"

        "last_touch" ->
          "if(level = 0, '', bvs[indexOf(firsts, arrayMax(hits))])"

        "step" ->
          "if(has(hits, firsts[#{f.attribution_step + 1}]), bvs[#{f.attribution_step + 1}], '')"
      end

    inner = """
          SELECT #{Groups.actor(ctx)} AS u, #{bd_col(bdx, "(#{any})")},
            [#{join(firsts)}] AS firsts, [#{join(bvs)}] AS bvs,
            arrayMin(arrayFilter(t -> t > 0, firsts)) AS anchor,
            arrayFilter(t -> t > 0 AND t <= anchor + #{f.window_ms}, firsts) AS hits
          FROM #{tbl(ctx, ast)}
          WHERE #{where}
          GROUP BY u
          HAVING anchor > 0 AND anchor < toUInt64(toUnixTimestamp64Milli(to_ts))
    """

    {inner, "length(hits)", "arraySort(hits)", b0}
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
     SELECT p.u AS u, if(ifNull(gb.gb_sx, '') = '', '$none', gb.gb_sx) AS bd, #{level} AS level, #{times} AS times
         FROM (#{inner}) AS p LEFT JOIN (#{sub}) AS gb ON p.b0 = gb.gb_g
     """, params}
  end

  defp per_user(breakdown, _ctx, inner, level, times, params) do
    bd = if breakdown, do: "if(b0 = '', '$none', b0)", else: "''"
    {"SELECT u, #{bd} AS bd, #{level} AS level, #{times} AS times FROM (#{inner})", params}
  end

  defp join(list), do: Enum.join(list, ", ")
end
