defmodule Ket.Cohorts.Actors do
  @moduledoc """
  The actors behind one number of an insight ("save as cohort", 02 §10.6 static cohorts): the SELECT of the
  canonical user ids (column `user_id`) of

    * a trends point: `%{"series" => i, "bucket" => ts, "breakdown" => value | nil}` (`ts` the bucket's `ts`,
      epoch seconds, as the result reports it; without `bucket`, the whole range). `wau`/`mau` points are the users
      active in the trailing 7/30 days of the bucket. A breakdown value of an event or user property, `$none` for
      unset; `$other` and group breakdowns are refused;
    * a funnel step: `%{"step" => k}` (1-based) is the users who reached step k; with `"dropoff" => true` those who
      reached step k-1 and not k; `"breakdown"` narrows to one first-step breakdown value;
    * a retention cell: `%{"cohort" => ts, "period" => k}`: the users of the start cohort `ts` (the row's `ts`) whom
      column k counts (period 0: the whole cohort), following `brackets` and `cumulative` as the chart does;
      `"breakdown"` narrows to one row value (`$none`, `$other` included).

  The insight is validated and compiled the same way as `insights.query` (same filters, range, timezone and
  limits), reusing the funnel outcome and the retention helpers, so the cohort matches the chart. Insights
  aggregated by group (`aggregation_group_type`) count groups, not users, and are refused.
  """
  alias Ket.{Error, Query}
  alias Ket.Query.{Filter, Funnels, Params, Prop, Range, Retention}

  @kinds ~w(trends funnel retention)

  @doc "`{:ok, {select_sql, params}}` for `select` of `query` (an insight AST map); `ctx_opts` as `Ket.Query.prepare/2`."
  @spec select_sql(map, map, keyword) :: {:ok, {String.t(), map}} | {:error, Error.t()}
  def select_sql(query, select, ctx_opts) when is_map(query) and is_map(select) do
    select = Map.new(select, fn {k, v} -> {to_string(k), v} end)

    with {:ok, ast, prep, ctx} <- Query.prepare(query, ctx_opts),
         :ok <- supported(ast) do
      kind(ast, prep, ctx, select)
    end
  end

  def select_sql(_, _, _), do: bad("query and select must be objects")

  defp supported(%{kind: k}) when k not in @kinds,
    do: bad("save as cohort takes a trends, funnel or retention insight")

  defp supported(%{aggregation_group_type: t}) when t != nil,
    do: bad("an insight aggregated by group counts groups, not users")

  defp supported(_), do: :ok

  # ---- trends ----

  defp kind(%{kind: "trends"} = ast, prep, ctx, sel) do
    with {:ok, i} <- index(sel["series"], length(ast.series), "series"),
         do: trends(ast, prep, ctx, sel, Enum.at(ast.series, i))
  end

  # ---- funnels ----

  defp kind(%{kind: "funnel"} = ast, prep, ctx, sel) do
    n = length(ast.series)
    drop = sel["dropoff"] == true

    with {:ok, k} <- index(sel["step"], n + 1, "step"),
         :ok <- if(k >= 1 and not (drop and k == 1), do: :ok, else: bad("invalid funnel step")),
         {with_sql, per_user, params} = Funnels.outcome(ast, prep, ctx, :current),
         {:ok, {bd, params}} <- funnel_bd(sel["breakdown"], params) do
      level = if drop, do: "level = #{k - 1}", else: "level >= #{k}"

      sql = """
      WITH #{with_sql}
      SELECT DISTINCT u AS user_id FROM (#{per_user}) WHERE #{level}#{bd}
      """

      {:ok, {sql, params.map}}
    end
  end

  # ---- retention ----

  defp kind(%{kind: "retention"} = ast, prep, ctx, sel) do
    %{type: type, bounds: bounds} = ast.retention
    # periods read after the range: up to the end of the last column, as the chart
    n = bounds |> List.last() |> elem(1)

    with {:ok, k} <- index(sel["period"], length(bounds), "period"),
         {:ok, c} <- ts(sel["cohort"], "cohort"),
         :ok <- retention_bd(ast.breakdown, sel["breakdown"]) do
      unit = prep.interval
      u = Range.interval_sql(unit)
      params = Params.new(ctx.env_id, prep.timezone, ctx.now)
      {with_sql, params} = Range.with_sql(prep.range, unit, :current, params)
      [start | rest] = ast.series
      {sc, params} = Retention.event_cond(start, ctx, params)
      {rc, params} = Retention.event_cond(List.first(rest, start), ctx, params)
      {where, params} = Retention.where(ast, prep, ctx, params)
      {bd_sel, from, params} = Retention.breakdown_sel(ast, ctx, where, sc, params)
      {cp, params} = Params.bind(params, c, "Int64")

      {bdw, params} =
        case sel["breakdown"] do
          nil ->
            {"", params}

          v ->
            {p, params} = Params.bind(params, v, "String")
            {" AND bd = #{p}", params}
        end

      starts =
        case type do
          "first_time" ->
            "if(first >= from_ts AND first < to_ts, [(#{Retention.pidx(unit, "first")}, #{Range.bucket_sql(unit, "first")})], [])"

          "recurring" ->
            "groupUniqArrayIf((#{Retention.pidx(unit, "ts")}, #{Range.bucket_sql(unit, "ts")}), #{sc} AND ts < to_ts)"
        end

      sql = """
      WITH #{with_sql},
           least(toTimeZone(#{Ket.Analytics.dialect().shift_local("toTimeZone(to_ts, {tz:String})", "+", n, u)}, 'UTC'), now_ts + toIntervalMillisecond(1)) AS ret_to
      SELECT DISTINCT u AS user_id FROM (
        SELECT #{ctx.canon_fn}(user_id) AS u, minIf(ts, #{sc}) AS first, #{bd_sel} AS bd, #{starts} AS starts,
               groupBitmapStateIf(toUInt32(#{Retention.pidx(unit, "ts")}), #{rc}) AS rets
        FROM #{from}
        WHERE #{where}
          AND ts >= from_ts AND ts < ret_to AND (#{sc} OR #{rc})
        GROUP BY u
      ) ARRAY JOIN starts AS st
      WHERE toUnixTimestamp(st.2) = #{cp} AND #{Retention.cell_hit(ast.retention, k)} = 1#{bdw}
      """

      {:ok, {sql, params.map}}
    end
  end

  defp trends(ast, prep, ctx, sel, s) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, :current, params)
    {e, params} = Params.bind(params, s.event, "String")

    {preds, params} =
      Enum.map_reduce(s.filters ++ ast.filters, params, &Filter.sql(&1, ctx, &2))

    {tests, params} = tests(ast, prep, ctx, params)

    with {:ok, {time, params}} <- trends_time(sel["bucket"], s.math, prep.interval, params),
         {:ok, {bd, from, params}} <- breakdown(ast.breakdown, sel["breakdown"], ctx, params) do
      where =
        ["env_id = {env:UUID}", "event = #{e}" | time] ++
          if(ast.exclude_bots, do: ["is_bot = 0"], else: []) ++ bd ++ preds ++ tests

      sql = """
      WITH #{with_sql}
      SELECT DISTINCT #{ctx.canon_fn}(user_id) AS user_id
      FROM #{from}
      WHERE #{Enum.join(where, "\n  AND ")}
      """

      {:ok, {sql, params.map}}
    end
  end

  # ---- pieces ----

  defp trends_time(nil, math, _unit, params) when math in ~w(wau mau) do
    {:ok,
     {["ts >= subtractDays(toStartOfDay(from_ts, {tz:String}), #{lookback(math)})", "ts < to_ts"],
      params}}
  end

  defp trends_time(nil, _math, _unit, params),
    do: {:ok, {["ts >= from_ts", "ts < to_ts"], params}}

  defp trends_time(b, math, unit, params) do
    with {:ok, b} <- ts(b, "bucket") do
      {bp, params} = Params.bind(params, b, "Int64")
      day = "toDate(toDateTime(#{bp}, {tz:String}), {tz:String})"

      time =
        if math in ~w(wau mau),
          do: [
            "toDate(ts, {tz:String}) >= subtractDays(#{day}, #{lookback(math)})",
            "toDate(ts, {tz:String}) <= #{day}",
            "ts < to_ts"
          ],
          else: [
            "ts >= from_ts",
            "ts < to_ts",
            "#{Range.bucket_sql(unit, "ts")} = toDateTime(#{bp}, {tz:String})"
          ]

      {:ok, {time, params}}
    end
  end

  defp lookback("wau"), do: 6
  defp lookback("mau"), do: 29

  defp breakdown(_bd, nil, ctx, params), do: {:ok, {[], "#{ctx.database}.events", params}}
  defp breakdown(nil, _v, _ctx, _params), do: bad("the insight has no breakdown")
  defp breakdown(_bd, "$other", _ctx, _params), do: bad("$other is not a single breakdown value")

  defp breakdown(_bd, v, _ctx, _params) when not (is_binary(v) or is_number(v)),
    do: bad("breakdown is a string")

  defp breakdown(%{scope: "user", prop: prop}, v, ctx, params) do
    {sub, params} = Filter.user_prop_sql(ctx, params, prop, "ub_u", "ub_sx")
    from = "#{ctx.database}.events LEFT JOIN (#{sub}) AS ub ON #{ctx.canon_fn}(user_id) = ub.ub_u"
    {p, params} = Params.bind(params, unnone(v), "String")
    {:ok, {["ifNull(ub.ub_sx, '') = #{p}"], from, params}}
  end

  defp breakdown(%{scope: "event", prop: prop}, v, ctx, params) do
    {:ok, ref} = Prop.resolve("event", prop)
    {sx, _, _} = Prop.exprs(ref)
    {p, params} = Params.bind(params, unnone(v), "String")
    {:ok, {["#{sx} = #{p}"], "#{ctx.database}.events", params}}
  end

  defp breakdown(_bd, _v, _ctx, _params),
    do: bad("save as cohort takes event or user property breakdowns")

  # the chart's own row value, so `$none` and `$other` (top `limit`) select their rows as shown
  defp retention_bd(_bd, nil), do: :ok
  defp retention_bd(nil, _v), do: bad("the insight has no breakdown")
  defp retention_bd(_bd, v) when is_binary(v), do: :ok
  defp retention_bd(_bd, _v), do: bad("breakdown is a string")

  defp funnel_bd(nil, params), do: {:ok, {"", params}}
  defp funnel_bd("$other", _params), do: bad("$other is not a single breakdown value")

  defp funnel_bd(v, params) when is_binary(v) do
    {p, params} = Params.bind(params, unnone(v), "String")
    {:ok, {" AND bd = #{p}", params}}
  end

  defp funnel_bd(_, _params), do: bad("breakdown is a string")

  defp unnone("$none"), do: ""
  defp unnone(v) when is_binary(v), do: v
  defp unnone(v), do: to_string(v)

  defp tests(%{exclude_test_accounts: true}, prep, ctx, params) do
    Enum.map_reduce(prep.test_filters, params, fn f, params ->
      {sql, params} = Filter.sql(f, ctx, params)
      {"NOT (#{sql})", params}
    end)
  end

  defp tests(_, _, _, params), do: {[], params}

  defp index(i, n, _what) when is_integer(i) and i >= 0 and i < n, do: {:ok, i}
  defp index(_, _, what), do: bad("invalid #{what}")

  defp ts(t, _what) when is_integer(t) and t >= 0 and t < 7_258_118_400, do: {:ok, t}
  defp ts(_, what), do: bad("#{what} is the result's ts (epoch seconds)")

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
