defmodule Ket.Query.Trends do
  @moduledoc """
  Trends compiler (02 §10.3): one statement for all series of an insight, a `UNION ALL` of one branch per
  series, then `ORDER BY ... WITH FILL` so every bucket of the range exists for every series and breakdown value.

  Every branch is scoped by `env_id = {env:UUID}`; event names, property values and ids are bound params; the
  only identifiers that reach the text are the database and canonical-id function names (validated by
  `Ket.Query.Ctx`), promoted column names (a fixed list) and whitelisted JSON keys (`Ket.Query.Prop`).

  Output columns: `s` (series index), `bd` (breakdown value, `''` without breakdown), `ts` (bucket start,
  epoch seconds), `bucket` (local ISO 8601 with offset) and `v` (Float64, NULL for an empty bucket of a
  property aggregate).
  """
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Groups, Limits, Params, Plan, Prop, Range}

  @zero_uuid "toUUID('00000000-0000-0000-0000-000000000000')"
  @quantiles %{"median" => "0.5", "p90" => "0.9", "p95" => "0.95", "p99" => "0.99"}

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)

    {branches, plans, params} =
      ast.series
      |> Enum.with_index()
      |> Enum.reduce({[], [], params}, fn {s, i}, {bs, ps, params} ->
        plan = Plan.choose(s, ast, prep, ctx)
        {sql, params} = branch(plan, s, i, ast, prep, ctx, params)
        {[sql | bs], [plan | ps], params}
      end)

    u = Range.interval_sql(prep.interval)

    sql = """
    WITH #{with_sql}
    SELECT s, bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, v
    FROM (
      SELECT s, bd, b, v FROM (
    #{branches |> Enum.reverse() |> Enum.join("\n  UNION ALL\n")}
      )
      ORDER BY s, bd, b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 #{u}
    )
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :trends,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: prep.interval,
       timezone: prep.timezone,
       plans: Enum.reverse(plans)
     }}
  end

  # ---- rollup branch ----

  defp branch(:rollup, s, i, _ast, prep, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")

    agg =
      if s.math == "total",
        do: "toNullable(toFloat64(sum(count)))",
        else: "toNullable(toFloat64(uniqMerge(users)))"

    sql = """
      SELECT toUInt8(#{i}) AS s, '' AS bd, #{Range.bucket_sql(prep.interval, "hour")} AS b, #{agg} AS v
      FROM #{ctx.database}.event_hourly
      WHERE env_id = {env:UUID} AND event = #{e} AND hour >= from_ts AND hour < to_ts
      GROUP BY b
    """

    {sql, params}
  end

  # ---- raw branches ----

  defp branch(:raw, s, i, ast, prep, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")
    {where, params} = where(s, e, ast, prep, ctx, params)
    {bd, from, params} = breakdown(ast.breakdown, ctx, sample_tbl(ctx, ast), params)

    if s.math in ~w(wau mau) do
      rolling(s, i, ast, ctx, bd, from, where, params)
    else
      {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)
      {agg, params} = agg(s, ast, ctx, params)
      bd_sql = bd_value(bd, top)

      sql = """
        SELECT toUInt8(#{i}) AS s, #{bd_sql} AS bd, #{Range.bucket_sql(prep.interval, "ts")} AS b, #{agg} AS v
        FROM #{from}
        WHERE #{where}
        GROUP BY bd, b
      """

      {sql, params}
    end
  end

  defp where(s, e, ast, prep, ctx, params) do
    base = ["env_id = {env:UUID}", "event = #{e}", "ts >= from_ts", "ts < to_ts"]

    base =
      if s.math in ~w(wau mau),
        do: List.replace_at(base, 2, "ts >= #{lookback(s.math)}"),
        else: base

    base = if ast.exclude_bots, do: base ++ ["is_bot = 0"], else: base
    base = base ++ Groups.actor_where(ctx)

    {preds, params} =
      Enum.map_reduce(s.filters ++ ast.filters, params, fn f, params ->
        Filter.sql(f, ctx, params)
      end)

    {tests, params} =
      if ast.exclude_test_accounts do
        Enum.map_reduce(prep.test_filters, params, fn f, params ->
          {sql, params} = Filter.sql(f, ctx, params)
          {"NOT (#{sql})", params}
        end)
      else
        {[], params}
      end

    {Enum.join(base ++ preds ++ tests, "\n    AND "), params}
  end

  defp lookback(math) do
    n = if math == "wau", do: 6, else: 29
    # from local midnight: a `from` with a time of day still gets the first bucket's whole window
    "subtractDays(toStartOfDay(from_ts, {tz:String}), #{n})"
  end

  # {string expression for the breakdown value (`''` = none), FROM clause (with a JOIN for user scope), params}
  defp breakdown(nil, _ctx, tbl, params), do: {"''", tbl, params}

  defp breakdown(%{scope: "user", prop: prop}, ctx, tbl, params) do
    {sub, params} = Filter.user_prop_sql(ctx, params, prop, "ub_u", "ub_sx")
    from = "#{tbl} LEFT JOIN (#{sub}) AS ub ON #{ctx.canon_fn}(user_id) = ub.ub_u"
    {"ifNull(ub.ub_sx, '')", from, params}
  end

  defp breakdown(%{scope: "group", group_type: t, prop: prop}, ctx, tbl, params)
       when is_binary(t) do
    i = Groups.index!(ctx, t)
    {sub, params} = Groups.prop_sql(ctx, params, i, prop, "gb_g", "gb_sx")
    from = "#{tbl} LEFT JOIN (#{sub}) AS gb ON group_#{i} = gb.gb_g"
    {"ifNull(gb.gb_sx, '')", from, params}
  end

  defp breakdown(%{scope: scope, prop: prop}, _ctx, tbl, params) do
    {:ok, ref} = Prop.resolve(scope, prop)
    {sx, _, _} = Prop.exprs(ref)
    {sx, tbl, params}
  end

  defp sample_tbl(ctx, %{sampling: nil}), do: "#{ctx.database}.events"
  # the fraction is a validated float: SAMPLE needs a literal, not a param
  defp sample_tbl(ctx, %{sampling: f}), do: "#{ctx.database}.events SAMPLE #{f}"

  defp none(raw), do: "if(#{raw} = '', '$none', #{raw})"

  # phase 1 of the two-phase top-N: the best `limit` values over the whole range, as a subquery
  defp top_n(nil, _s, _ctx, _bd, _from, _where, params), do: {nil, params}

  defp top_n(b, s, ctx, bd, from, where, params) do
    {agg, params} = rank_agg(s, ctx, params)

    sql = """
    SELECT #{none(bd)} AS bdv FROM #{from} WHERE #{where}
        GROUP BY bdv ORDER BY #{agg} DESC NULLS LAST, bdv ASC LIMIT #{b.limit}
    """

    {sql, params}
  end

  defp bd_value("''", nil), do: "''"
  defp bd_value(bd, nil), do: none(bd)
  defp bd_value(bd, top), do: "if(#{none(bd)} IN (#{top}), #{none(bd)}, '$other')"

  # ---- aggregates ----

  # Every aggregate is Nullable(Float64), so WITH FILL pads empty buckets with NULL for all series alike
  # and the shaper decides (0 for counting maths, nil for the rest).
  defp agg(s, ast, ctx, params) do
    {sql, params} = agg_sql(s, ast, ctx, params)
    {"toNullable(#{sql})", params}
  end

  defp agg_sql(s, ast, ctx, params) do
    scale = if ast.sampling, do: " * #{1 / ast.sampling}", else: ""

    case s.math do
      "total" ->
        {"toFloat64(count())#{scale}", params}

      m when m in ~w(unique_users dau) ->
        {"toFloat64(uniq(#{canon(ctx)}))", params}

      "unique_sessions" ->
        {"toFloat64(uniqIf(session_id, session_id != #{@zero_uuid}))", params}

      "per_user_avg" ->
        {"toFloat64(count()) / uniq(#{canon(ctx)})", params}

      "sum" ->
        {"toFloat64(sum(#{nx(s)}))#{scale}", params}

      m when m in ~w(avg min max) ->
        {"toFloat64(#{m}(#{nx(s)}))", params}

      m when is_map_key(@quantiles, m) ->
        {"toFloat64(quantile(#{@quantiles[m]})(#{nx(s)}))", params}
    end
  end

  # what the top-N ranks by: the series' own aggregate; rolling uniques rank by uniques over the range
  defp rank_agg(%{math: m} = s, ctx, params) do
    if m in ~w(wau mau),
      do: {"uniq(#{canon(ctx)})", params},
      else: agg(s, %{sampling: nil}, ctx, params)
  end

  # the counted actor: canonical user, or a group key with `aggregation_group_type`
  defp canon(ctx), do: Groups.actor(ctx)

  defp nx(s) do
    {:ok, ref} = Prop.resolve("event", s.prop)
    {_, _, nx} = Prop.exprs(ref)
    nx
  end

  # ---- rolling uniques (wau, mau): users active in the trailing N days, per day ----

  defp rolling(s, i, ast, ctx, bd, from, where, params) do
    n = if s.math == "wau", do: 7, else: 30
    {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)

    sql = """
      SELECT toUInt8(#{i}) AS s, bd, toDateTime(dd, {tz:String}) AS b, toNullable(toFloat64(uniq(u))) AS v
      FROM (
        SELECT bd, u, addDays(d, k) AS dd
        FROM (
          SELECT toDate(ts, {tz:String}) AS d, #{canon(ctx)} AS u, #{bd_value(bd, top)} AS bd
          FROM #{from}
          WHERE #{where}
          GROUP BY d, u, bd
        ) ARRAY JOIN range(#{n}) AS k
      )
      WHERE dd >= toDate(from_fill) AND toDateTime(dd, {tz:String}) < to_ts
      GROUP BY bd, dd
    """

    {sql, params}
  end
end
